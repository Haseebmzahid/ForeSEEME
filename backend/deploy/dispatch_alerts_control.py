"""Explicit dispatch deployment/verification; imports perform no cloud operations.

Reuses compute-risk's deadline, execution-state and scheduler pause checks.
Dispatch logic and stored document shapes remain in the runtime job.
"""
from __future__ import annotations

import json
import math
import os
from pathlib import Path
import re
import subprocess
from datetime import datetime, timezone

# The shell entrypoints execute this file directly; make backend importable first.
if __package__ in (None, ''):
    import sys
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from deploy.compute_risk_control import Controller as ComputeController
from deploy.compute_risk_control import execution_state, timestamp, validate_image

PREFIX = 'DISPATCH_ALERTS_'
RETRY_PREFIX = 'DISPATCH_RETRY_'
RETRY_JOB = 'dispatch_alert_retries'
RETRY_ARGS = ('--deliveries-only', '--watch-seconds', '70')
RETRY_RUNTIME_PERMISSIONS = {
    'datastore.databases.get',
    'datastore.entities.create', 'datastore.entities.delete', 'datastore.entities.get',
    'datastore.entities.list', 'datastore.entities.update', 'cloudmessaging.messages.create',
}
REQUIRED = ('PROJECT_ID', 'REGION', 'IMAGE', 'SA_JOBS', 'SA_SCHEDULER',
            'FIRESTORE_AUTH_MODE', 'LOG_LEVEL', 'VERIFY_TIMEOUT_SECONDS',
            'VERIFY_MAX_AGE_SECONDS') + tuple(PREFIX + k for k in
                ('JOB_NAME', 'SCHEDULER_NAME', 'SCHEDULE', 'TIME_ZONE', 'TIMEOUT', 'MEMORY', 'CPU'))
APIS = {'run.googleapis.com', 'cloudscheduler.googleapis.com', 'artifactregistry.googleapis.com',
        'firestore.googleapis.com', 'fcm.googleapis.com', 'iam.googleapis.com',
        'cloudresourcemanager.googleapis.com', 'serviceusage.googleapis.com', 'logging.googleapis.com',
        'cloudbilling.googleapis.com'}
OUTCOMES = {'sent', 'token_invalid', 'skipped_idempotent', 'skipped_throttled', 'failed',
            'queued', 'retry_scheduled', 'enqueue_failed', 'suppressed', 'skipped_no_token'}
RETRY_OUTCOMES = {'sent', 'retry_scheduled', 'undelivered', 'suppressed', 'token_invalid',
                  'stale', 'storage_error'}


def validate_config(env):
    for key in REQUIRED:
        if not env.get(key) or any(c in env[key] for c in '\n\r'):
            raise ValueError(f'Missing or invalid {key}')
    project = env['PROJECT_ID']
    if not re.fullmatch(r'[a-z][a-z0-9-]{4,28}[a-z0-9]', project):
        raise ValueError('Invalid PROJECT_ID')
    for key in ('FIREBASE_PROJECT_ID', 'GCLOUD_PROJECT', 'GOOGLE_CLOUD_PROJECT'):
        if env.get(key) and env[key] != project:
            raise ValueError('Conflicting project configuration')
    if env['FIRESTORE_AUTH_MODE'] != 'attached' or env.get('FIRESTORE_EMULATOR_HOST') or env.get('GOOGLE_APPLICATION_CREDENTIALS'):
        raise ValueError('Dispatch deployment requires attached identity, explicit project, no emulator/key file')
    for key in ('SA_JOBS', 'SA_SCHEDULER'):
        if not re.fullmatch(r'[a-z0-9-]+@' + re.escape(project) + r'\.iam\.gserviceaccount\.com', env[key]):
            raise ValueError(f'{key} must belong to PROJECT_ID')
    for key in ('REGION', PREFIX + 'JOB_NAME', PREFIX + 'SCHEDULER_NAME'):
        if not re.fullmatch(r'[a-z][a-z0-9-]{0,62}', env[key]):
            raise ValueError(f'Invalid {key}')
    validate_image(env)
    for key in ('VERIFY_TIMEOUT_SECONDS', 'VERIFY_MAX_AGE_SECONDS'):
        if not env[key].isdigit() or int(env[key]) < 1:
            raise ValueError(f'Invalid {key}')
    if not re.fullmatch(r'[1-9][0-9]*s', env[PREFIX + 'TIMEOUT']):
        raise ValueError('DISPATCH_ALERTS_TIMEOUT must be positive seconds')
    if int(env['VERIFY_TIMEOUT_SECONDS']) <= int(env[PREFIX + 'TIMEOUT'][:-1]):
        raise ValueError('Verification timeout must exceed task timeout')
    if not re.fullmatch(r'[1-9][0-9]*(Mi|Gi)', env[PREFIX + 'MEMORY']) or env[PREFIX + 'CPU'] not in ('1', '2', '4', '8'):
        raise ValueError('Invalid dispatch runtime resources')
    if env['LOG_LEVEL'] not in ('INFO', 'DEBUG'):
        raise ValueError('LOG_LEVEL must retain INFO job_run evidence')
    if env[PREFIX + 'TIME_ZONE'] != 'UTC':
        raise ValueError('Dispatch deployment requires UTC time zone')
    fields = env[PREFIX + 'SCHEDULE'].split()
    if len(fields) != 5:
        raise ValueError('Schedule requires five numeric cron fields')
    for field, lower, upper in zip(fields, (0, 0, 1, 1, 0), (59, 23, 31, 12, 6)):
        for part in field.split(','):
            match = re.fullmatch(r'(\*|[0-9]+(?:-[0-9]+)?)(?:/([0-9]+))?', part)
            if not match or (match[2] is not None and int(match[2]) == 0):
                raise ValueError('Invalid numeric cron schedule')
            if match[1] != '*':
                bounds = [int(v) for v in match[1].split('-')]
                if any(v < lower or v > upper for v in bounds) or bounds[0] > bounds[-1]:
                    raise ValueError('Cron field out of range')


def valid_count(value):
    # Cloud Logging JSON numbers may serialize whole counts as doubles.
    return type(value) in (int, float) and math.isfinite(value) and value >= 0 and value == int(value)


def assert_report(signal, heartbeat, started, now, max_age, *, job='dispatch_alerts'):
    began, finished = timestamp(signal['startedAt']), timestamp(signal['finishedAt'])
    if not started <= began <= finished <= now or (now - finished).total_seconds() > max_age:
        raise ValueError('Stale or unrelated dispatch signal')
    counts = signal['counts']
    is_retry_worker = job == 'dispatch_alert_retries'
    allowed = RETRY_OUTCOMES if is_retry_worker else OUTCOMES
    unhealthy = {'undelivered', 'token_invalid', 'storage_error', 'retry_scheduled'} if is_retry_worker else {
        'failed', 'enqueue_failed', 'queued', 'retry_scheduled', 'token_invalid',
    }
    if not isinstance(counts, dict) or any(k not in allowed or not valid_count(v) for k, v in counts.items()):
        raise ValueError('Invalid dispatch outcome counts')
    metrics = signal.get('metrics')
    required = ({'due_found', 'claimed', 'oldest_overdue_retry_seconds'} if is_retry_worker
                else {'targeting_completed', 'targeting_failed'})
    if (not isinstance(metrics, dict) or not required <= metrics.keys()
            or any(not valid_count(v) for v in metrics.values())
            or heartbeat.get('metrics') != metrics):
        raise ValueError('Invalid dispatch health metrics')
    if (any(counts.get(key, 0) for key in unhealthy)
            or (not is_retry_worker and not metrics['targeting_completed'])
            or any(metrics.get(key, 0) for key in (
                'targeting_failed', 'delivery_storage_error', 'queue_read_failed', 'lease_lost',
                'delivery_undelivered', 'delivery_retry_scheduled', 'delivery_token_invalid'))
            or signal.get('status') != 'ok' or signal.get('job') != job
            or signal.get('heartbeatWritten') is not True or signal.get('alert') is not False
            or signal.get('error') is not None):
        raise ValueError('Dispatch run is failed/degraded or heartbeat was not written')
    if not valid_count(signal.get('total')) or signal['total'] != sum(counts.values()):
        raise ValueError('Inconsistent dispatch total')
    if not isinstance(heartbeat.get('counts'), dict) or any(not valid_count(v) for v in heartbeat['counts'].values()) or not valid_count(heartbeat.get('total')):
        raise ValueError('Invalid persisted heartbeat counts')
    if heartbeat.get('job') != job or heartbeat.get('status') != 'ok' or heartbeat.get('ok') is not True or heartbeat.get('error') is not None or heartbeat.get('counts') != counts or heartbeat.get('total') != signal['total']:
        raise ValueError('Persisted heartbeat does not prove successful dispatch')
    if timestamp(heartbeat['startedAt']) != began or timestamp(heartbeat['finishedAt']) != finished:
        raise ValueError('Heartbeat belongs to another dispatch run')
    # Zero sends is healthy per the existing job contract; not proof of device delivery.
    return counts


class Controller(ComputeController):
    def __init__(self, env, *, retry=False, **kwargs):
        # Map only the names used by the reference transport/pause helper.
        # No risk settings are supplied, required or deployed for dispatch.
        env = dict(env)
        self.retry = retry
        self.job = RETRY_JOB if retry else 'dispatch_alerts'
        self.job_args = ('-m', 'app.jobs.dispatch_alerts') + (RETRY_ARGS if retry else ())
        self.regular_job = env.get(PREFIX + 'JOB_NAME')
        self.regular_scheduler = env.get(PREFIX + 'SCHEDULER_NAME')
        if retry:
            for key in ('JOB_NAME', 'SCHEDULER_NAME', 'SCHEDULE', 'TIME_ZONE', 'TIMEOUT', 'MEMORY', 'CPU'):
                env[PREFIX + key] = env.get(RETRY_PREFIX + key, '')
            env['SA_JOBS'] = env.get('SA_RETRY_JOBS', '')
        env['COMPUTE_RISK_JOB_NAME'] = env.get(PREFIX + 'JOB_NAME', '')
        env['COMPUTE_RISK_SCHEDULER_NAME'] = env.get(PREFIX + 'SCHEDULER_NAME', '')
        super().__init__(env, **kwargs)
        self.db = None
        self.job_exists = False

    def validate(self):
        e = self.env
        validate_config(e)
        if not self.retry:
            return
        if e['SA_JOBS'] == e['SA_SCHEDULER']:
            raise ValueError('Retry runtime and Scheduler must use separate identities')
        if not self.regular_job or not re.fullmatch(r'[a-z][a-z0-9-]{0,62}', self.regular_job):
            raise ValueError('Set the existing regular dispatch job name for coordination preflight')
        if not re.fullmatch(r'[a-zA-Z0-9_.]{3,64}', e.get(RETRY_PREFIX + 'RUNTIME_ROLE', '')):
            raise ValueError('Set the project custom role ID for the retry runtime')
        if e[PREFIX + 'JOB_NAME'] == self.regular_job or e[PREFIX + 'SCHEDULER_NAME'] == self.regular_scheduler:
            raise ValueError('Retry job and schedule names must differ from regular dispatch')
        if e[PREFIX + 'SCHEDULE'] != '* * * * *' or int(e[PREFIX + 'TIMEOUT'][:-1]) < 120:
            raise ValueError('Retry requires a one-minute cadence and at least 120s task timeout')
        indexes = json.loads((Path(__file__).resolve().parents[2] / 'firestore.indexes.json').read_text(encoding='utf-8'))
        expected = [('uid', 'ASCENDING'), ('category', 'ASCENDING'), ('status', 'ASCENDING'), ('createdAt', 'DESCENDING')]
        if not any(
            index['collectionGroup'] == 'alertDispatchLog' and index['queryScope'] == 'COLLECTION'
            and [(field['fieldPath'], field.get('order')) for field in index['fields']] == expected
            for index in indexes['indexes']
        ):
            raise ValueError('Checked-in dispatch throttle index is missing')

    def _call(self, args):
        # Defense in depth: this controller cannot provision prerequisite infrastructure.
        allowed = (
            ('config', 'get-value', 'project'), ('auth', 'list'),
            ('auth', 'application-default', 'print-access-token'), ('services', 'list'),
            ('artifacts', 'docker', 'images', 'describe'), ('iam', 'service-accounts', 'describe'),
            ('iam', 'roles', 'describe'),
            ('projects', 'get-iam-policy'), ('projects', 'describe'),
            ('billing', 'projects', 'describe'), ('logging', 'read'),
            *(('run', 'jobs', action) for action in ('list', 'describe', 'get-iam-policy', 'create', 'update', 'execute')),
            ('run', 'jobs', 'executions', 'describe'),
            *(('scheduler', 'jobs', action) for action in ('list', 'describe', 'pause', 'resume')),
            ('scheduler', 'jobs', 'create', 'http'), ('scheduler', 'jobs', 'update', 'http'),
        )
        if not any(tuple(args[:len(prefix)]) == prefix for prefix in allowed):
            raise ValueError('Forbidden dispatch provisioning command')
        process_env = dict(os.environ)
        # gcloud can otherwise offer to enable disabled APIs even for read commands.
        process_env['CLOUDSDK_CORE_SHOULD_PROMPT_TO_ENABLE_API'] = 'false'
        process_env['CLOUDSDK_CORE_DISABLE_PROMPTS'] = 'true'
        timeout = self.remaining(60)
        try:
            return subprocess.run(['gcloud', *args, '--quiet'], check=True, text=True,
                                  capture_output=True, stdin=subprocess.DEVNULL,
                                  env=process_env, timeout=timeout).stdout.strip()
        except (subprocess.SubprocessError, OSError) as exc:
            raise RuntimeError(f'gcloud {args[0]} {args[1]} failed ({type(exc).__name__})') from None

    def operator_db(self):
        if self.db is None:
            if self.db_factory:
                self.db = self.db_factory()
            else:
                # The verifier uses operator ADC; the deployed job uses attached ADC.
                os.environ['FIREBASE_PROJECT_ID'] = self.env['PROJECT_ID']
                os.environ['FIRESTORE_AUTH_MODE'] = 'adc'
                from app.jobs.firestore_runtime import get_firestore_client
                self.db = get_firestore_client()
        return self.db

    def preflight(self):
        e = self.env
        self.validate()
        if self.call(['config', 'get-value', 'project']) != e['PROJECT_ID']:
            raise ValueError('gcloud active project mismatch')
        if not self.call(['auth', 'list', '--filter=status:ACTIVE', '--format=value(account)']):
            raise ValueError('No active gcloud identity')
        if not self.call(['auth', 'application-default', 'print-access-token']):
            raise ValueError('Operator ADC unavailable')
        enabled = set(self.call(['services', 'list', '--enabled', f'--project={e["PROJECT_ID"]}',
                                 '--format=value(config.name)']).splitlines())
        missing = APIS - enabled
        if missing:
            raise ValueError('Required APIs are not already enabled: ' + ', '.join(sorted(missing)))
        project = json.loads(self.call(['projects', 'describe', e['PROJECT_ID'], '--format=json']))
        if project.get('projectId') != e['PROJECT_ID'] or project.get('lifecycleState') != 'ACTIVE' or not str(project.get('projectNumber', '')).isdigit():
            raise ValueError('Project identity/state could not be confirmed')
        billing = json.loads(self.call(['billing', 'projects', 'describe', e['PROJECT_ID'], '--format=json']))
        if billing.get('projectId') != e['PROJECT_ID'] or billing.get('billingEnabled') is not True:
            raise ValueError('Project billing is not already enabled')
        self.call(['artifacts', 'docker', 'images', 'describe', e['IMAGE'], f'--project={e["PROJECT_ID"]}', '--format=json'])
        for key in ('SA_JOBS', 'SA_SCHEDULER'):
            account = json.loads(self.call(['iam', 'service-accounts', 'describe', e[key],
                                           f'--project={e["PROJECT_ID"]}', '--format=json']))
            if account.get('disabled') or account.get('email') != e[key]:
                raise ValueError(f'{key} is disabled or mismatched')
        jobs = json.loads(self.run('run', 'jobs', 'list', '--format=json'))
        self.job_exists = any(j['metadata']['name'] == e[PREFIX + 'JOB_NAME'] for j in jobs)
        if self.retry:
            regular = json.loads(self.run('run', 'jobs', 'describe', self.regular_job, '--format=json'))
            spec = regular['spec']['template']['spec']['template']['spec']
            container, = spec['containers']
            if (container.get('image') != e['IMAGE'] or container.get('command') != ['python']
                    or container.get('args') != ['-m', 'app.jobs.dispatch_alerts']
                    or {'name': 'FIREBASE_PROJECT_ID', 'value': e['PROJECT_ID']} not in container.get('env', [])):
                raise ValueError('Regular dispatch must already use the same fenced image and Firestore project')
        policy = json.loads(self.call(['projects', 'get-iam-policy', e['PROJECT_ID'], '--format=json']))
        def has_role(policy, email, role):
            return any(b.get('role') == role and 'serviceAccount:' + email in b.get('members', [])
                       and not b.get('condition') for b in policy.get('bindings', []))
        agent = f'service-{project["projectNumber"]}@gcp-sa-cloudscheduler.iam.gserviceaccount.com'
        if not has_role(policy, agent, 'roles/cloudscheduler.serviceAgent'):
            raise ValueError('Scheduler service agent requires its pre-existing roles/cloudscheduler.serviceAgent binding')
        if self.retry:
            role_id = e[RETRY_PREFIX + 'RUNTIME_ROLE']
            role_name = f'projects/{e["PROJECT_ID"]}/roles/{role_id}'
            role = json.loads(self.call(['iam', 'roles', 'describe', role_id,
                                         f'--project={e["PROJECT_ID"]}', '--format=json']))
            if (role.get('name') != role_name or role.get('deleted') or role.get('stage') == 'DISABLED'
                    or set(role.get('includedPermissions', [])) != RETRY_RUNTIME_PERMISSIONS
                    or not has_role(policy, e['SA_JOBS'], role_name)):
                raise ValueError('Retry runtime must have its reviewed least-privilege role')
        else:
            for role in ('roles/datastore.user', 'roles/firebasecloudmessaging.admin'):
                if not has_role(policy, e['SA_JOBS'], role):
                    raise ValueError(f'SA_JOBS requires pre-existing unconditional {role}')
        if self.retry or not has_role(policy, e['SA_SCHEDULER'], 'roles/run.invoker'):
            job_policy = json.loads(self.run('run', 'jobs', 'get-iam-policy', e[PREFIX + 'JOB_NAME'], '--format=json')) if self.job_exists else {}
            if not has_role(job_policy, e['SA_SCHEDULER'], 'roles/run.invoker'):
                raise ValueError('SA_SCHEDULER requires roles/run.invoker on the existing dispatch job')
        # Prove operator read access before scheduler mutation. An absent first-run heartbeat is allowed.
        self.operator_db().collection('jobHeartbeats').document(self.job).get(timeout=30)
        if self.retry:
            from app.jobs.alerting.delivery import utc_now
            from app.jobs.alerting.firestore_deliveries import FirestoreDeliveries
            from app.jobs.alerting.worker_lease import WorkerLease
            db = self.operator_db()
            deliveries = FirestoreDeliveries(db)
            now = utc_now()
            WorkerLease(db).ref.get(timeout=5)
            deliveries.due_deliveries(now, 1)
            deliveries.oldest_overdue_retry(now)
            deliveries.retry_is_throttled({'uid': 'index-preflight', 'category': 'respiratory', 'eventId': ''}, now)

    def job_command(self, exists):
        e = self.env
        return ('run', 'jobs', 'update' if exists else 'create', e[PREFIX + 'JOB_NAME'],
                 f'--image={e["IMAGE"]}', f'--service-account={e["SA_JOBS"]}', '--command=python',
                 '--args=' + ','.join(self.job_args),
                 f'--set-env-vars=LOG_LEVEL={e["LOG_LEVEL"]},FIREBASE_PROJECT_ID={e["PROJECT_ID"]},FIRESTORE_AUTH_MODE=attached',
                 f'--memory={e[PREFIX + "MEMORY"]}', f'--cpu={e[PREFIX + "CPU"]}',
                 f'--task-timeout={e[PREFIX + "TIMEOUT"]}', '--tasks=1', '--parallelism=1', '--max-retries=0')

    def deploy_job(self):
        self.run(*self.job_command(self.job_exists))

    def verify_runtime(self):
        e = self.env
        job = json.loads(self.run('run', 'jobs', 'describe', e[PREFIX + 'JOB_NAME'], '--format=json'))
        template = job['spec']['template']['spec']
        spec = template['template']['spec']
        if len(spec['containers']) != 1 or int(template.get('taskCount', 1)) != 1 or int(spec.get('maxRetries', 3)) != 0:
            raise ValueError('Dispatch verification requires one container/task and zero retries')
        container = spec['containers'][0]
        if container.get('image') != e['IMAGE'] or container.get('command') != ['python'] or container.get('args') != list(self.job_args) or spec.get('serviceAccountName') != e['SA_JOBS']:
            raise ValueError('Dispatch runtime command/image/identity mismatch')
        if self.retry and (int(template.get('parallelism', 1)) != 1 or int(spec['timeoutSeconds']) != int(e[PREFIX + 'TIMEOUT'][:-1])):
            raise ValueError('Retry runtime parallelism or timeout mismatch')
        variables = {v['name']: v.get('value') for v in container.get('env', [])}
        expected = dict(LOG_LEVEL=e['LOG_LEVEL'], FIREBASE_PROJECT_ID=e['PROJECT_ID'], FIRESTORE_AUTH_MODE='attached')
        if any(variables.get(k) != v for k, v in expected.items()) or any(k in variables for k in ('GOOGLE_APPLICATION_CREDENTIALS', 'FIRESTORE_EMULATOR_HOST')):
            raise ValueError('Dispatch runtime project/authentication mismatch')
        if any(variables.get(k, e['PROJECT_ID']) != e['PROJECT_ID'] for k in ('GCLOUD_PROJECT', 'GOOGLE_CLOUD_PROJECT')):
            raise ValueError('Dispatch runtime project conflict')
        if self.retry and any(k.startswith('ALERT_DELIVERY_') for k in variables):
            raise ValueError('Retry runtime requires reviewed default delivery limits')

    def verify(self):
        self.verify_runtime()
        started = datetime.now(timezone.utc)
        self.deadline = self.clock() + int(self.env['VERIFY_TIMEOUT_SECONDS'])
        response = json.loads(self.run('run', 'jobs', 'execute', self.env[PREFIX + 'JOB_NAME'], '--async', '--format=json'))
        execution = response.get('metadata', {}).get('name')
        if not execution or not re.fullmatch(r'[a-z0-9-]+', execution):
            raise ValueError('Execute did not return a specific dispatch execution')
        while True:
            self.remaining(1)
            body = json.loads(self.run('run', 'jobs', 'executions', 'describe', execution, '--format=json'))
            if body.get('metadata', {}).get('name') != execution or timestamp(body['metadata']['creationTimestamp']) < started:
                raise ValueError('Old or unrelated dispatch execution')
            if any(c.get('type') in ('Failed', 'Cancelled') and c.get('status') == 'True' for c in body.get('status', {}).get('conditions', [])):
                raise RuntimeError('Dispatch execution failed or cancelled')
            if execution_state(body):
                break
            self.sleep(self.remaining(5))
        query = (f'resource.type="cloud_run_job" AND resource.labels.job_name="{self.env[PREFIX + "JOB_NAME"]}" '
                 f'AND resource.labels.location="{self.env["REGION"]}" '
                 f'AND labels."run.googleapis.com/execution_name"="{execution}" '
                 f'AND jsonPayload.event="job_run" AND jsonPayload.job="{self.job}"')
        while True:
            self.remaining(1)
            logs = json.loads(self.call(['logging', 'read', query, f'--project={self.env["PROJECT_ID"]}', '--format=json', '--limit=100']))
            if len(logs) > 1:
                raise ValueError('Ambiguous dispatch run signal')
            if logs:
                signal = logs[0]['jsonPayload']
                break
            self.sleep(self.remaining(5))
        heartbeat = self.operator_db().collection('jobHeartbeats').document(self.job).get(timeout=self.remaining(30)).to_dict() or {}
        counts = assert_report(signal, heartbeat, started, datetime.now(timezone.utc), int(self.env['VERIFY_MAX_AGE_SECONDS']), job=self.job)
        self.remaining(1)
        self.deadline = None
        print(f'Verified dispatch execution {execution}: ok; counts={counts}')
        return counts

    def scheduler_command(self, exists):
        e = self.env
        return ('scheduler', 'jobs', 'update' if exists else 'create', 'http', e[PREFIX + 'SCHEDULER_NAME'],
                 f'--schedule={e[PREFIX + "SCHEDULE"]}', f'--time-zone={e[PREFIX + "TIME_ZONE"]}',
                 f'--uri=https://run.googleapis.com/v2/projects/{e["PROJECT_ID"]}/locations/{e["REGION"]}/jobs/{e[PREFIX + "JOB_NAME"]}:run',
                 '--http-method=POST', f'--oauth-service-account-email={e["SA_SCHEDULER"]}',
                 '--max-retry-attempts=0')

    def dry_run(self):
        self.validate()
        e = self.env
        return {
            'job': ['gcloud', *self.job_command(False), f'--project={e["PROJECT_ID"]}', f'--region={e["REGION"]}'],
            'scheduler': ['gcloud', *self.scheduler_command(False), f'--project={e["PROJECT_ID"]}', f'--location={e["REGION"]}'],
            'health': self.job,
            'runtimeRole': e[RETRY_PREFIX + 'RUNTIME_ROLE'],
            'runtimePermissions': sorted(RETRY_RUNTIME_PERMISSIONS),
            'cloudPrerequisites': ['job-scoped Scheduler run.jobs.run', 'runtime Firestore read/write and FCM send',
                                   'Firestore indexes READY', 'upgrade regular dispatch to the same fenced image first'],
        }

    def activate(self, exists):
        e = self.env
        self.run(*self.scheduler_command(exists), location=True)
        if exists:
            self.run('scheduler', 'jobs', 'resume', e[PREFIX + 'SCHEDULER_NAME'], location=True)
        state = json.loads(self.run('scheduler', 'jobs', 'describe', e[PREFIX + 'SCHEDULER_NAME'], '--format=json', location=True))
        if state.get('state') != 'ENABLED':
            raise ValueError('Dispatch scheduler activation was not confirmed')

    def execute(self, provision=False):
        self.preflight()  # No mutation unless all required prerequisites are confirmed.
        try:
            exists = self.pause_existing()
            if provision:
                self.deploy_job()
            self.verify()
            if provision:
                self.activate(exists)
        except Exception as failure:
            # A CLI timeout can occur after remote success. Use a fresh cleanup budget.
            self.deadline = None
            try:
                self.pause_existing()
            except Exception as cleanup:
                raise RuntimeError(f'Dispatch operation failed ({type(failure).__name__}); compensating scheduler pause also failed ({type(cleanup).__name__}). Schedule state is unknown; operator action required.') from failure
            raise


def main(argv=None):
    import sys
    argv = sys.argv[1:] if argv is None else argv
    if argv == ['retry-plan']:
        print(json.dumps(Controller(dict(os.environ), retry=True).dry_run(), indent=2))
        return 0
    if argv not in (['provision'], ['verify'], ['retry-provision'], ['retry-verify'], ['retry-preflight']):
        raise ValueError('Use provision, verify, retry-plan, retry-preflight, retry-provision or retry-verify')
    action = argv[0]
    controller = Controller(dict(os.environ), retry=action.startswith('retry-'))
    if action == 'retry-preflight':
        controller.preflight()
    else:
        controller.execute(provision=action.endswith('provision'))
    return 0


if __name__ == '__main__':
    import sys
    try:
        sys.exit(main())
    except Exception as exc:
        print(f'Dispatch deployment/verification failed: {type(exc).__name__}: {exc}', file=sys.stderr)
        sys.exit(1)

from types import SimpleNamespace

import pytest

from scripts import set_admin_claim as recovery


RECOVERY_EMAIL = "administrator@example.test"


@pytest.fixture
def account(monkeypatch):
    app = SimpleNamespace(project_id=recovery.RECOVERY_PROJECT)
    user = SimpleNamespace(
        uid="original-uid",
        email=RECOVERY_EMAIL,
        email_verified=True,
        disabled=False,
        custom_claims={"otherRole": "reviewer"},
        provider_data=[SimpleNamespace(provider_id="google.com")],
        _data={"mfaInfo": [{"phoneInfo": "redacted-fixture"}, {"totpInfo": {}}]},
        user_metadata=SimpleNamespace(
            creation_timestamp=1, last_sign_in_timestamp=2, last_refresh_timestamp=3,
        ),
    )
    reads = []
    writes = []

    def by_email(email, *, app):
        assert email == RECOVERY_EMAIL
        assert app.project_id == recovery.RECOVERY_PROJECT
        return user

    def by_uid(uid, *, app):
        reads.append(uid)
        assert uid == user.uid
        return user

    def write(uid, claims, *, app):
        writes.append(uid)
        user.custom_claims = claims.copy()

    monkeypatch.setattr(recovery.auth, "get_user_by_email", by_email)
    monkeypatch.setattr(recovery.auth, "get_user", by_uid)
    monkeypatch.setattr(recovery.auth, "set_custom_user_claims", write)
    return app, user, reads, writes


def test_inspection_never_mutates_account_or_prints_factor_details(account, capsys):
    app, user, reads, writes = account
    recovery._recover_existing(app, email=RECOVERY_EMAIL, expected_uid=None, inspect_only=True)
    assert reads == [user.uid]
    assert writes == []
    assert "admin" not in user.custom_claims
    output = capsys.readouterr().out
    assert '"firebaseSecondFactors": ["phone", "totp"]' in output
    assert "redacted-fixture" not in output


@pytest.mark.parametrize("existing_claim", [None, False, True])
def test_restores_only_claim_on_original_uid_and_reads_back(account, existing_claim):
    app, user, reads, writes = account
    if existing_claim is not None:
        user.custom_claims["admin"] = existing_claim
    recovery._recover_existing(app, email=RECOVERY_EMAIL, expected_uid=user.uid, inspect_only=False)
    assert user.custom_claims == {"admin": True, "otherRole": "reviewer"}
    assert reads == [user.uid, user.uid]
    assert writes == ([] if existing_claim else [user.uid])


@pytest.mark.parametrize(
    "field,value",
    [("email_verified", False), ("disabled", True), ("email", "wrong@example.com")],
)
def test_rejects_unexpected_account_state(account, field, value):
    app, user, _, writes = account
    setattr(user, field, value)
    with pytest.raises(ValueError, match="conflicts"):
        recovery._recover_existing(app, email=RECOVERY_EMAIL, expected_uid=user.uid, inspect_only=False)
    assert writes == []


def test_rejects_a_different_uid(account):
    app, _, reads, writes = account
    with pytest.raises(ValueError, match="conflicts"):
        recovery._recover_existing(app, email=RECOVERY_EMAIL, expected_uid="different", inspect_only=False)
    assert reads == []
    assert writes == []


def test_reports_missing_readback_instead_of_repeating_write(account, monkeypatch):
    app, user, reads, _ = account
    writes = []
    monkeypatch.setattr(
        recovery.auth, "set_custom_user_claims",
        lambda uid, claims, *, app: writes.append(uid),
    )
    with pytest.raises(ValueError, match="read-back conflicts"):
        recovery._recover_existing(app, email=RECOVERY_EMAIL, expected_uid=user.uid, inspect_only=False)
    assert reads == [user.uid, user.uid]
    assert writes == [user.uid]


def test_requires_configured_recovery_email_before_adc(monkeypatch):
    monkeypatch.delenv("FORESEE_ADMIN_RECOVERY_EMAIL", raising=False)
    with pytest.raises(SystemExit) as error:
        recovery.main([RECOVERY_EMAIL, "--adc", "--project", recovery.RECOVERY_PROJECT, "--inspect"])
    assert error.value.code == 2


def test_rejects_project_mismatch_before_adc(monkeypatch):
    monkeypatch.setenv("GOOGLE_CLOUD_PROJECT", "another-project")
    with pytest.raises(ValueError, match="conflicts"):
        recovery._recovery_app(recovery.RECOVERY_PROJECT)

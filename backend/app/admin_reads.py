"""Allow-listed projections for the existing administrator screens."""

from datetime import datetime
from typing import Generic, TypeVar

from fastapi import HTTPException
from pydantic import BaseModel


T = TypeVar("T")


class Page(BaseModel, Generic[T]):
    items: list[T]
    next: str | None


class AuditEntry(BaseModel):
    id: str
    action: str = ""
    target: str = ""
    summary: str = ""
    authorUid: str = ""
    authorEmail: str = ""
    createdAt: datetime
    outcome: str | None = None
    requestId: str | None = None


class ArticleBlock(BaseModel):
    kind: str
    text: str


class ArticleView(BaseModel):
    id: str
    title: str = ""
    summary: str = ""
    sourceName: str = ""
    sourceUrl: str = ""
    topic: str | None = None
    verified: bool = True
    authority: str | None = None
    publishedAt: str | datetime | None = None
    lastVerifiedAt: str | datetime | None = None
    categories: list[str] = []
    content: list[ArticleBlock] = []


class UserView(BaseModel):
    id: str
    name: str | None = None
    email: str = ""
    status: str | None = None
    authDisabled: bool = False
    createdAt: str | datetime | None = None


class OverrideView(BaseModel):
    city: str
    riskLevel: str | None = None
    disease: str = ""
    reason: str = ""
    authorUid: str = ""
    authorEmail: str = ""
    createdAt: datetime | None = None
    active: bool = True
    expiresAt: datetime | None = None


class Heartbeat(BaseModel):
    job: str
    status: str
    startedAt: datetime
    finishedAt: datetime
    durationMs: int = 0
    total: int = 0
    counts: dict[str, int] = {}
    error: str | None = None
    lastSuccessfulAt: datetime | None = None
    lastSuccessfulModelVersion: str | None = None


class AccountMetrics(BaseModel):
    totalUsers: int
    activeUsers: int
    measurementWindowDays: int
    generatedAt: datetime


class ModelStatus(BaseModel):
    version: str
    generatedAt: datetime


class Dashboard(BaseModel):
    heartbeats: list[Heartbeat]
    alertVolume: int | None
    accounts: AccountMetrics | None
    deployedModel: ModelStatus | None
    latestModel: ModelStatus | None


def metric(db, name):
    data = db.collection("operationalMetrics").document(name).get(timeout=5).to_dict()
    if data and data.get("aggregationStatus") == "failed":
        raise HTTPException(503, detail={"code": "aggregation_unavailable"})
    return data


def dashboard(db):
    heartbeats = []
    for job in ("compute_risk", "dispatch_alerts", "weekly_report"):
        data = db.collection("jobHeartbeats").document(job).get(timeout=5).to_dict()
        if data is not None:
            heartbeats.append(Heartbeat.model_validate({
                **data, "job": job, "error": "Job execution failed" if data.get("error") else None,
            }))
    alerts = metric(db, "alerts")
    accounts = metric(db, "accounts")
    deployed = metric(db, "deployedModel")
    latest = db.collection("riskEstimates").order_by("generatedAt", direction="DESCENDING").limit(1).get(timeout=5)
    estimate = latest[0].to_dict() if latest else None
    return Dashboard(
        heartbeats=heartbeats, alertVolume=alerts["totalAlerts"] if alerts else None,
        accounts=AccountMetrics.model_validate(accounts) if accounts else None,
        deployedModel=ModelStatus(version=deployed["version"], generatedAt=deployed["verifiedAt"]) if deployed else None,
        latestModel=ModelStatus(version=estimate.get("modelVersion") or "",
                                generatedAt=estimate["generatedAt"]) if estimate else None,
    )


def document(db, collection, key, model, *, id_field="id"):
    snapshot = db.collection(collection).document(key).get(timeout=5)
    data = snapshot.to_dict()
    return model.model_validate({**data, id_field: key}) if data is not None else None


def page(db, collection, model, cursor, limit, *, order=None, descending=False):
    ref = db.collection(collection)
    query = ref.order_by(order or "__name__",
                         direction="DESCENDING" if descending else "ASCENDING")
    if order:
        query = query.order_by("__name__", direction="DESCENDING" if descending else "ASCENDING")
    if cursor:
        after = ref.document(cursor).get(timeout=5)
        if not after.exists:
            raise HTTPException(409, detail={"code": "refresh_required"})
        query = query.start_after(after)
    snapshots = query.limit(limit + 1).get(timeout=5)
    selected = snapshots[:limit]
    return {
        "items": [model.model_validate({**item.to_dict(), "id": item.id}) for item in selected],
        "next": selected[-1].id if len(snapshots) > limit else None,
    }

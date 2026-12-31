from __future__ import annotations

from fastapi import APIRouter, HTTPException, Request, Response

from lifeprism.s3_service import S3Input, S3Result, S3Service
from lifeprism.shared import DomainError

router = APIRouter(prefix="/api/v1/sync/s3", tags=["object-storage"])


def register(action: str) -> None:
    def invoke(request: Request, response: Response, body: S3Input) -> S3Result:
        response.headers["Cache-Control"] = "no-store"
        service: S3Service = request.app.state.s3
        try:
            return service.execute(action, body)
        except Exception as exc:
            code = exc.code if isinstance(exc, DomainError) else "S3_OPERATION_FAILED"
            raise HTTPException(
                status_code=400, detail=code, headers={"Cache-Control": "no-store"}
            ) from None

    router.add_api_route(
        "/" + action, invoke, methods=["POST"], name="s3_" + action.replace("-", "_")
    )


for operation in [
    "status",
    "config",
    "probe",
    "recovery-key",
    "init",
    "join",
    "sync",
    "snapshot",
    "restore",
    "backup-verify",
    "prepare-retirement",
    "handover",
    "resume-handover",
    "complete-retirement",
    "rejoin",
    "emergency-handover",
    "cancel-retirement",
    "retire-mobile",
    "lan-config-transfer",
    "revoke-transfer",
    "pre-merge-backup",
    "restore-backup",
    "prepare-change",
    "disconnect",
    "rebuild",
    "rotate",
    "reveal",
    "channel",
    "auto",
]:
    register(operation)

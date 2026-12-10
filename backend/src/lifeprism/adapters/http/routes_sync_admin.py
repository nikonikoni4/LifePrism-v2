from __future__ import annotations

from collections.abc import Awaitable, Callable
from typing import Annotated

from fastapi import APIRouter, Depends, Query, Request

from lifeprism.adapters.http.schemas import (
    PairedPeerResponse,
    PairingChallengeCreateRequest,
    PairingChallengeResponse,
    SyncHostInfoResponse,
    SyncHostRuntimeInfo,
)
from lifeprism.bootstrap import AppContainer
from lifeprism.shared import ConflictError


def _get_container(request: Request) -> AppContainer:
    container: AppContainer = request.app.state.container
    return container


def _get_sync_host_info(request: Request) -> SyncHostRuntimeInfo | None:
    info: SyncHostRuntimeInfo | None = getattr(request.app.state, "sync_host_info", None)
    return info


ContainerDep = Annotated[AppContainer, Depends(_get_container)]
SyncHostInfoDep = Annotated[SyncHostRuntimeInfo | None, Depends(_get_sync_host_info)]

router = APIRouter(prefix="/api/v1/sync", tags=["sync-pairing-admin"])


@router.get("/host-info", response_model=SyncHostInfoResponse)
def get_sync_host_info(
    container: ContainerDep,
    sync_host_info: SyncHostInfoDep,
) -> SyncHostInfoResponse:
    return SyncHostInfoResponse.from_runtime(
        host_instance_id=str(container.instance_id),
        info=sync_host_info,
    )


@router.post("/refresh-network", response_model=SyncHostInfoResponse)
async def refresh_sync_network(
    request: Request,
    container: ContainerDep,
    sync_host_info: SyncHostInfoDep,
) -> SyncHostInfoResponse:
    refresher: Callable[[], Awaitable[SyncHostRuntimeInfo]] | None = getattr(
        request.app.state, "sync_network_refresher", None
    )
    if refresher is not None:
        updated = await refresher()
        request.app.state.sync_host_info = updated
        return SyncHostInfoResponse.from_runtime(
            host_instance_id=str(container.instance_id),
            info=updated,
        )
    return SyncHostInfoResponse.from_runtime(
        host_instance_id=str(container.instance_id),
        info=sync_host_info,
    )


@router.post("/pairing/challenge", response_model=PairingChallengeResponse, status_code=201)
def create_pairing_challenge(
    body: PairingChallengeCreateRequest,
    container: ContainerDep,
    sync_host_info: SyncHostInfoDep,
) -> PairingChallengeResponse:
    if sync_host_info is not None and not sync_host_info.enabled:
        raise ConflictError(
            sync_host_info.error_detail or "LAN Sync Host is currently disabled",
            code=sync_host_info.error_code or "SYNC_HOST_DISABLED",
        )
    challenge = container.pairing_service.create_challenge(
        ttl_seconds=body.ttl_seconds,
        cert_fingerprint=body.cert_fingerprint,
    )
    return PairingChallengeResponse.from_domain(challenge)


@router.get("/pairing/peers", response_model=list[PairedPeerResponse])
def list_paired_peers(
    container: ContainerDep,
    include_revoked: Annotated[bool, Query()] = False,
) -> list[PairedPeerResponse]:
    peers = container.pairing_service.list_peers(include_revoked=include_revoked)
    return [PairedPeerResponse.from_domain(p) for p in peers]


@router.delete("/pairing/peers/{peer_id}", response_model=PairedPeerResponse)
def revoke_paired_peer(peer_id: str, container: ContainerDep) -> PairedPeerResponse:
    revoked = container.pairing_service.revoke_peer(peer_id)
    return PairedPeerResponse.from_domain(revoked)

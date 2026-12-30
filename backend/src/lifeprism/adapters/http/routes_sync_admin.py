from __future__ import annotations

from collections.abc import Awaitable, Callable
from typing import Annotated

from fastapi import APIRouter, Depends, Query, Request

from lifeprism.adapters.http.schemas import (
    DeviceIdentityResponse,
    PairedPeerResponse,
    PairingChallengeCreateRequest,
    PairingChallengeResponse,
    SyncHostInfoResponse,
    SyncHostRuntimeInfo,
    UpdateDeviceNameRequest,
)
from lifeprism.bootstrap import AppContainer
from lifeprism.infra.provider_transfer import AuthorizeProviders, CancelGrant, TransferStatus
from lifeprism.infra.sync_requests import SyncRequestStatus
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


@router.get("/device", response_model=DeviceIdentityResponse)
def get_sync_device(container: ContainerDep) -> DeviceIdentityResponse:
    profile = container.device_identity.get_local_profile()
    known = container.device_identity.list_known_devices()
    return DeviceIdentityResponse.from_domain(profile, known)


@router.put("/device", response_model=DeviceIdentityResponse)
def update_sync_device(
    body: UpdateDeviceNameRequest,
    container: ContainerDep,
) -> DeviceIdentityResponse:
    profile = container.device_identity.rename_local_device(body.device_name)
    known = container.device_identity.list_known_devices()
    return DeviceIdentityResponse.from_domain(profile, known)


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
    return [
        PairedPeerResponse.from_domain(
            p,
            activity=container.pairing_service.get_peer_activity(p.peer_id),
            is_online=container.sync_requests.is_peer_online(p.peer_id),
        )
        for p in peers
    ]


@router.delete("/pairing/peers/{peer_id}", response_model=PairedPeerResponse)
def revoke_paired_peer(peer_id: str, container: ContainerDep) -> PairedPeerResponse:
    revoked = container.pairing_service.revoke_peer(peer_id)
    container.s3_transfers.forget(peer_id)
    container.provider_transfers.forget(peer_id)
    container.sync_requests.forget_peer(peer_id)
    return PairedPeerResponse.from_domain(revoked)


@router.post("/requests", response_model=SyncRequestStatus, status_code=201)
def create_sync_request(
    container: ContainerDep,
    sync_host_info: SyncHostInfoDep,
) -> SyncRequestStatus:
    if sync_host_info is not None and not sync_host_info.enabled:
        raise ConflictError(
            sync_host_info.error_detail or "同步服务未开启。请先开启局域网同步开关",
            code=sync_host_info.error_code or "SYNC_HOST_DISABLED",
        )
    return container.sync_requests.create_request()


@router.get("/requests/current", response_model=SyncRequestStatus | None)
def get_current_sync_request(container: ContainerDep) -> SyncRequestStatus | None:
    return container.sync_requests.current_status()


@router.post("/requests/cancel", response_model=SyncRequestStatus | None)
def cancel_sync_request(container: ContainerDep) -> SyncRequestStatus | None:
    return container.sync_requests.cancel_request()


@router.post("/provider-transfers", status_code=201)
def authorize_provider_transfer(
    body: AuthorizeProviders, container: ContainerDep, sync_host_info: SyncHostInfoDep
) -> TransferStatus:
    if sync_host_info is not None and not sync_host_info.enabled:
        raise ConflictError("请先启用局域网连接", code="SYNC_HOST_DISABLED")
    return container.provider_transfers.authorize(body)


@router.get("/provider-transfers/{peer_id}")
def get_provider_transfer_status(peer_id: str, container: ContainerDep) -> TransferStatus | None:
    return container.provider_transfers.status(peer_id)


@router.post("/provider-transfers/revoke")
def revoke_provider_transfer(body: CancelGrant, container: ContainerDep) -> TransferStatus:
    return container.provider_transfers.finish(body.peer_id, body, "revoked")

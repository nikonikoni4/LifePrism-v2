from __future__ import annotations

from typing import Annotated

from fastapi import APIRouter, Depends, Query, Request

from lifeprism.adapters.http.schemas import (
    PairedPeerResponse,
    PairingChallengeCreateRequest,
    PairingChallengeResponse,
)
from lifeprism.bootstrap import AppContainer


def _get_container(request: Request) -> AppContainer:
    container: AppContainer = request.app.state.container
    return container


ContainerDep = Annotated[AppContainer, Depends(_get_container)]

router = APIRouter(prefix="/api/v1/sync/pairing", tags=["sync-pairing-admin"])


@router.post("/challenge", response_model=PairingChallengeResponse, status_code=201)
def create_pairing_challenge(
    body: PairingChallengeCreateRequest,
    container: ContainerDep,
) -> PairingChallengeResponse:
    challenge = container.pairing_service.create_challenge(
        ttl_seconds=body.ttl_seconds,
        cert_fingerprint=body.cert_fingerprint,
    )
    return PairingChallengeResponse.from_domain(challenge)


@router.get("/peers", response_model=list[PairedPeerResponse])
def list_paired_peers(
    container: ContainerDep,
    include_revoked: Annotated[bool, Query()] = False,
) -> list[PairedPeerResponse]:
    peers = container.pairing_service.list_peers(include_revoked=include_revoked)
    return [PairedPeerResponse.from_domain(p) for p in peers]


@router.delete("/peers/{peer_id}", response_model=PairedPeerResponse)
def revoke_paired_peer(peer_id: str, container: ContainerDep) -> PairedPeerResponse:
    revoked = container.pairing_service.revoke_peer(peer_id)
    return PairedPeerResponse.from_domain(revoked)

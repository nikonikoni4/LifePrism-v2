"""Per-pair delivery boundary. No new routes on the production LAN host."""

from collections.abc import Callable
from dataclasses import dataclass

from lifeprism.contexts.sync.application.pairing import PairingService
from lifeprism.contexts.transfer.application.mailbox import Envelope, TransferError
from lifeprism.shared import InstanceId


@dataclass(frozen=True, slots=True, repr=False)
class PairedDelivery:
    """One direction of an authenticated exchange, with a trusted slot-to-peer binding."""

    pairing: PairingService
    peer_id: str
    instance_id: InstanceId
    sender: str
    recipient: str
    request_token: Callable[[], str]
    accept: Callable[[Envelope, int], None]

    def deliver(self, item: Envelope, now: int) -> bool:
        peer = self.pairing.authenticate_token(self.request_token())
        if (
            peer is None
            or peer.peer_id != self.peer_id
            or peer.peer_instance_id != self.instance_id
            or (item.sender, item.recipient) != (self.sender, self.recipient)
        ):
            raise TransferError("Pairing no longer matches the transfer")
        try:
            self.accept(item, now)
        except (ConnectionError, TimeoutError):
            # The receiver may have committed already. Fallback uses the same immutable ID.
            return False
        return True

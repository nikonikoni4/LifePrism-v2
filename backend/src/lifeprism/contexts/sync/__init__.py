"""Sync bounded context (pure protocol & Quint-verified DVV/LWW merge core).

Network/HTTP/mDNS/object-storage transport adapters live at the top layer in adapters/sync/,
alongside adapters/http/, and delegate inward to SyncEngine via SyncTransportPort.
"""

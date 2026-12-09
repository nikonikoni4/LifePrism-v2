from __future__ import annotations


class DomainError(Exception):
    """Base class for pure business errors decoupled from HTTP status codes."""

    def __init__(self, message: str, *, code: str = "DOMAIN_ERROR") -> None:
        super().__init__(message)
        self.code = code


class ValidationError(DomainError):
    """Raised when input data violates a domain invariant or field rule."""

    def __init__(self, message: str, *, code: str = "VALIDATION_ERROR") -> None:
        super().__init__(message, code=code)


class NotFoundError(DomainError):
    """Raised when a requested entity does not exist."""

    def __init__(self, message: str, *, code: str = "NOT_FOUND") -> None:
        super().__init__(message, code=code)


class ConflictError(DomainError):
    """Raised when a mutation conflicts with existing state (e.g. duplicate key)."""

    def __init__(self, message: str, *, code: str = "CONFLICT") -> None:
        super().__init__(message, code=code)


class InvalidTransitionError(DomainError):
    """Raised when an entity state transition is disallowed."""

    def __init__(self, message: str, *, code: str = "INVALID_TRANSITION") -> None:
        super().__init__(message, code=code)


class DataIntegrityError(DomainError):
    """Raised when content fails cryptographic digest or storage integrity verification."""

    def __init__(self, message: str, *, code: str = "DATA_INTEGRITY_ERROR") -> None:
        super().__init__(message, code=code)

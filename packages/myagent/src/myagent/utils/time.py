import datetime

_UTC_US_FMT = "%Y-%m-%dT%H:%M:%S.%fZ"


def format_utc_us(dt: datetime.datetime) -> str:
    """将带时区的 datetime 格式化为定长 27 字节规范 UTC 字符串（YYYY-MM-DDTHH:MM:SS.ffffffZ）。"""
    if dt.tzinfo is None or dt.utcoffset() is None:
        raise ValueError("Naive datetime is forbidden; pass a timezone-aware datetime.")
    return dt.astimezone(datetime.UTC).strftime(_UTC_US_FMT)


def parse_utc(raw: str) -> datetime.datetime:
    """解析带时区偏移的 ISO-8601 时间戳并归一化为 UTC datetime，拒收无时区 naive 字符串。"""
    dt = datetime.datetime.fromisoformat(raw)
    if dt.tzinfo is None or dt.utcoffset() is None:
        raise ValueError(f"Timestamp must include timezone offset or 'Z', got {raw!r}")
    return dt.astimezone(datetime.UTC)


def now() -> str:
    """返回当前 UTC 时间的 27 字节定长规范字符串（YYYY-MM-DDTHH:MM:SS.ffffffZ）。"""
    return format_utc_us(datetime.datetime.now(datetime.UTC))

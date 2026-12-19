"""Per-run evidence. A model request may classify multiple keys and many activity spans."""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Literal

from lifeprism.shared.model_metrics import ModelMetrics

STAGES = {
    "describe": "应用描述生成",
    "analyze": "长时标题分析",
    "single": "单用途应用分类",
    "short": "短时多用途分类",
    "long": "长时多用途分类",
}
REASONS = {
    "NO_MODEL": "未指定模型。请检查模型服务",
    "CREDENTIAL": "无法读取模型密钥。请重新配置",
    "AUTH": "认证失败。请检查密钥和权限",
    "PAYMENT": "模型服务要求付费。请检查余额",
    "RATE_LIMIT": "模型请求受限。请检查配额或稍后重试",
    "TIMEOUT": "模型请求超时",
    "NETWORK": "无法连接模型服务",
    "SERVICE": "模型服务异常",
    "PARAMETERS": "请检查接口地址、模型名称和参数",
    "RESPONSE": "接口响应结构异常",
    "EMPTY": "模型返回空内容",
    "TRUNCATED": "模型输出达到长度上限",
    "INVALID_JSON": "模型返回的 JSON 格式错误",
    "INVALID_SHAPE": "分类结果结构错误",
    "MISSING": "模型遗漏该分类对象",
    "ABSTAIN": "模型无法判断",
    "UNKNOWN_ID": "分类 ID 不存在或已禁用",
    "HIERARCHY": "父子分类不匹配",
    "DEFERRED": "前序请求失败。未发送",
    "CHANGED": "记录已修改或删除。未写入",
    "TREE_CHANGED": "分类树已变化。等待重新处理",
    "STOPPED": "配置已变化或服务停止",
    "DATABASE": "活动数据读写失败。等待下次重试",
    "INTERNAL": "分类流程异常。等待下次重试",
}


@dataclass
class ModelCall:
    stage: str
    activity_ids: list[str]
    metrics: ModelMetrics = field(default_factory=ModelMetrics)
    duration_ms: int = 0
    error: str | None = None
    location: str | None = None
    issues: dict[str, str] = field(default_factory=dict[str, str])

    def reason(self) -> str | None:
        code = self.error or next(iter(self.issues.values()), None)
        if not code:
            return None
        return (
            STAGES[self.stage]
            + " · "
            + REASONS[code]
            + (" · " + self.location if self.location else "")
        )


@dataclass
class ClassificationItem:
    activity_id: str
    outcome: Literal["model", "cache", "filtered", "waiting", "failed", "skipped", "abstained"]
    label: str | None = None
    error: str | None = None
    attempts: int = 0
    retry_at: str | None = None
    representative: str | None = None
    app: str | None = None
    title: str | None = None
    started_at: str | None = None
    category_id: str | None = None
    subcategory_id: str | None = None


@dataclass
class ClassificationRun:
    id: str
    started_at: str
    trigger: Literal["manual", "auto"]
    status: Literal["success", "partial", "failed", "skipped"]
    duration_ms: int
    total: int
    cached: int
    classified: int
    failed: int
    filtered: int
    groups: int
    skipped: int
    abstained: int
    requests: int
    error: str | None
    trace: bool


@dataclass
class ClassificationDetail:
    run: ClassificationRun
    items: list[ClassificationItem]
    calls: list[ModelCall]
    reasons: dict[str, str]
    stages: dict[str, str]


@dataclass
class ClassificationPage:
    runs: list[ClassificationRun]
    count: int
    total: int
    cached: int
    classified: int
    failed: int
    abstained: int
    requests: int

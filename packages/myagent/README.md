# myagent

LifePrism 仓内维护的 Python 3.12 Agent 内核。源码与离线测试起点为原 agent 仓库的 `675e7df`。已排除废弃的 Session 实现及独立评测项目的模型和文件工具，重试策略由测试替身提供。

在仓库根目录运行 `uv --directory packages/myagent run pytest`。该包不依赖 LifePrism 服务或模型密钥。

## waterfall订阅契约

裁决链的订阅方与最终回调必须是异步函数。每个订阅方接收事件和下一步回调。需要后续裁决时调用 `await next_handler()`，并合并返回值。为一批工具调用检查路径时，前一层拒绝单项仍须让后续检查处理其余调用。注册方在使用期间应保留订阅对象的强引用。

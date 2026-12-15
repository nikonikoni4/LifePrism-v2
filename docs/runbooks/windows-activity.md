# 在 Windows 验证电脑活动采集

从仓库根目录运行以下 PowerShell 命令。测试时只打开用于验证的窗口。开启采集后，前台应用文件名、窗口标题与起止时间会保存在指定目录的 SQLite 库中。

## 单独启动采集后端

```powershell
$activityDir = Join-Path (Get-Location) '.local/activity-demo'
uv --directory backend run lifeprism-backend serve --data-dir $activityDir --disable-sync-host --monitor-activity --idle-seconds 5
```

1. 启动后移动鼠标或敲击一次键盘，让目标应用保持在前台。
2. 停止操作至少 10 秒。可以让应用在此期间自动更新标题。
3. 再次操作。最后按 Ctrl+C 正常停止后端，等待写入完成。
4. 检查最近的区间。以下查询只显示 UTC 时间和时长。

```powershell
uv --directory backend run python -c "import sqlite3,sys; from pathlib import Path; db=sqlite3.connect((Path(sys.argv[1])/'lifeprism.db').as_uri()+'?mode=ro',uri=True); print(db.execute('SELECT started_at, ended_at, round((julianday(ended_at)-julianday(started_at))*86400,3) FROM window_activity WHERE deleted_at IS NULL ORDER BY started_at DESC LIMIT 10').fetchall()); db.close()" $activityDir
```

最后一次有效输入后的 5 秒计入使用时长，其后到下一次输入之间应留空。省略 `--idle-seconds 5` 即使用默认 180 秒。锁屏、无法读取前台窗口或采样长时间中断会提前结束当前片段。

## 随开发版桌面端启动

采集默认关闭。若要在开发版中开启，先退出已有桌面实例，再在新 PowerShell 窗口运行以下命令。此模式使用桌面端自己的开发数据目录和同步配置，活动明细会参与同步。

```powershell
$env:LIFEPRISM_MONITOR_ACTIVITY = '1'
try { just dev } finally { Remove-Item Env:LIFEPRISM_MONITOR_ACTIVITY }
```

## 复验状态机

使用 Quint 0.35.0、Java 21 和 Apalache 0.62.4。TLC 需要 Quint 缓存中包含该版本的 Apalache JAR。首次运行可先执行 `quint verify backend/formal/activity.qnt --invariant safe --max-steps 3` 让 Quint 安装依赖。

```powershell
quint verify backend/formal/activity.qnt --backend tlc --invariant safe
uv --directory backend run pytest -q tests/unit/test_activity.py tests/integration/test_window_activity.py
```

运行以下负例时应看到 `Invariant violated`。它模拟旧版在持续电源请求下使用延长超时的情况。

```powershell
quint run backend/formal/activity.qnt --step legacy --invariant safe --seed 0x777 --max-steps 1
```

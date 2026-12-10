# iOS 真机局域网同步测试指南（纯 Windows + 云端打包方案 A）

本指南说明如何在 **纯 Windows 电脑** 下，通过 GitHub Actions 编译未签名 `.ipa` 并侧载到 iPhone 真机，与本地 Windows v2 后端完成局域网配对与双向同步实测。

---

## 前提条件

- Windows 电脑与 iPhone（**iOS 16.0+**）连接**同一局域网 Wi-Fi**（路由器需关闭 AP 隔离 / 访客网络隔离）。
- 一个 GitHub 账号（私有仓库使用 `macos-15` Runner，会消耗账户的 GitHub Actions 免费分钟额度，macOS 分钟按 10 倍计费）。
- 一个普通 Apple ID（免费 Personal Team 即可）以及 Windows 侧载工具 **Sideloadly**（或 **AltStore / SideStore**）+ USB 数据线。

---

## 步骤 1：通过 GitHub Actions 编译未签名 `.ipa`

1. 在 GitHub 创建一个**私有仓库**，确保默认分支为 `main`（`workflow_dispatch` 按钮需要在默认分支上可见），并推送代码：
   ```pwsh
   git remote add origin https://github.com/<你的用户名>/LifePrism.git
   git push -u origin main
   ```
2. 打开仓库页面 → **Actions** → 选中 **iOS Unsigned IPA Build** → 点击 **Run workflow**（默认 `Release`）。
3. 流水线会自动执行三道关卡：
   - 显式固定 `macos-15` 上的 **Xcode 16.x** 工具链（`DEVELOPER_DIR` 对 `swift test` 与 `xcodebuild` 一致）；
   - 运行 `swift test`（校验 [sync_canonical_v1.json](../../contracts/fixtures/sync_canonical_v1.json) 跨端黄金测试向量与双向同步引擎）；
   - 通过 `xcodegen` + `xcodebuild` 生成未签名应用，并用 `PlistBuddy` 强校验 `Info.plist` 权限键后打包为 `LifePrism-unsigned.ipa`。
4. 运行完成后（约 2–5 分钟），在页面底部 **Artifacts** 下载 `LifePrism-unsigned-ipa` 并解压得到 `LifePrism-unsigned.ipa`。

---

## 步骤 2：在 Windows 上签名安装到 iPhone

1. 打开 **Sideloadly**，通过 USB 连接 iPhone 并在手机上点击「信任此电脑」。
2. 将 `LifePrism-unsigned.ipa` 拖入 Sideloadly，填入你的免费 Apple ID，点击 **Start** 完成自动签名与安装。
3. 首次安装后在 iPhone 上完成开发签名启动前提：
   - 开启 **设置 → 隐私与安全性 → 开发者模式** 并按提示重启手机（iOS 16+ 开发签名 App 的启动前提）；
   - 进入 **设置 → 通用 → VPN 与设备管理 → 开发者 App → 信任你的 Apple ID**。

---

## 步骤 3：启动 Windows 后端并放行局域网防火墙

1. **放行 Windows 防火墙**（管理员 PowerShell，测完后可按需删除）：
   ```pwsh
   New-NetFirewallRule -DisplayName "LifePrism Sync HTTPS (8443)" -Direction Inbound -Protocol TCP -LocalPort 8443 -Action Allow -Profile Private
   New-NetFirewallRule -DisplayName "LifePrism mDNS (UDP 5353)" -Direction Inbound -Protocol UDP -LocalPort 5353 -Action Allow -Profile Private
   ```
2. **启动 Windows v2 后端**（在仓库根目录执行，使用隔离目录 `.local/ios-test`，绝不触碰真实个人数据；因 `uv --directory backend` 会切换工作目录至 `backend/`，故传 `../.local/ios-test`）：
   ```pwsh
   uv --directory backend run python -m lifeprism serve --data-dir ../.local/ios-test --local-port 8765 --sync-port 8443
   ```
3. 在该终端输出中找到包含 `"event":"ready"` 的 JSON 行（保持该窗口运行）：
   - 确认 `"sync_enabled":true`；
   - 记下其中的 `local_api_token`。

---

## 步骤 4：生成配对信息并在 iPhone 完成配对与同步

1. 打开第二个 PowerShell 窗口，把 `<TOKEN>` 替换为上一步 `ready` JSON 里的 `local_api_token`，先检查宿主状态并生成一次性配对 JSON（默认 300 秒有效、单次使用）：
   ```pwsh
   $token = "<TOKEN>"
   $headers = @{ "X-LifePrism-Token" = $token }
   $info = Invoke-RestMethod -Uri "http://127.0.0.1:8765/api/v1/sync/host-info" -Headers $headers
   if (-not $info.enabled -or -not $info.port -or -not $info.tls_fingerprint -or $info.lan_addresses.Count -eq 0) {
       throw "Sync Host 未就绪或未检测到可用局域网 IPv4：$($info | ConvertTo-Json -Compress)"
   }
   Write-Host "检测到的局域网地址：$($info.lan_addresses -join ', ')"
   $lanIp = $info.lan_addresses[0]  # 若有多网卡/VPN，请替换为 iPhone 可达的 Wi-Fi 局域网 IP

   $chalBody = @{ cert_fingerprint = $info.tls_fingerprint } | ConvertTo-Json -Compress
   $chal = Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:8765/api/v1/sync/pairing/challenge" -Headers $headers -ContentType "application/json; charset=utf-8" -Body $chalBody
   $payload = [ordered]@{
       url              = "https://$($lanIp):$($info.port)"
       pair_code        = $chal.pair_code
       cert_fingerprint = $info.tls_fingerprint
       host_instance_id = $chal.host_instance_id
   } | ConvertTo-Json -Compress
   $payload
   ```
2. （可选）先在 Windows 端写一条测试日记，方便同步后在手机直接看到（使用 UTF-8 字节以兼容 Windows PowerShell 5.1 中文编码）：
   ```pwsh
   $diaryBody = [System.Text.Encoding]::UTF8.GetBytes('{"content_md":"# Windows 测试日记\n\n来自局域网 TLS 同步！"}')
   Invoke-RestMethod -Method Put -Uri "http://127.0.0.1:8765/api/v1/diaries/2026-12-10" -Headers $headers -ContentType "application/json; charset=utf-8" -Body $diaryBody
   ```
3. 在 iPhone 打开 **LifePrism**（首次弹出「允许查找本地网络上的设备」时**务必点允许**）：
   - 进入 **「配对」** Tab：
     - **安全原则**：点击 Bonjour 列表项**仅填入局域网地址**，不会自动信任网络广播的指纹；
     - 将上面生成的 `$payload` 发到手机剪贴板点 **「从剪贴板粘贴配对 JSON」**（或将 `$payload` 生成二维码后点 **「扫描 Windows 配对二维码」**），以从 Windows 可信来源填入固定指纹与一次性配对码；
   - 点击 **「发起配对」**，成功后 Token 与固定指纹会写入 iOS Keychain（仅本机、不随 iCloud 同步；本地 SQLite 与媒体也已排除 iCloud 备份）。
4. 进入 **「同步」** Tab 点击 **「立即双向同步」**，并按三项验收：
   - 在手机 **「日记」** Tab 核对出现 Windows 刚写的日记，并新建/修改日记、从相册附加一张图片后再次同步；
   - 在 Windows PowerShell 通过本地 API 验收正文、媒体元数据与二进制三项（也可顺带检查 `.local/ios-test/diary/` 与 `.local/ios-test/media/` 落盘）：
     ```pwsh
     Invoke-RestMethod -Uri "http://127.0.0.1:8765/api/v1/diaries/2026-12-10" -Headers $headers
     $media = Invoke-RestMethod -Uri "http://127.0.0.1:8765/api/v1/media?owner_type=diary&owner_id=2026-12-10" -Headers $headers
     $media | Format-Table id, media_kind, ext, size_bytes, sha256
     # 验收二进制已落盘（返回 200）：
     # Invoke-WebRequest -Method Head -Uri "http://127.0.0.1:8765/api/v1/media/blobs/$($media[0].sha256)" -Headers $headers | Select-Object StatusCode, Headers
     ```
   - 可故意双端离线改同一天日记再同步，在手机端验证 **冲突副本全文查看 / 复制** 与 **「标记已解决」** 双向传播。

---

## 常见问题排查

- **Bonjour 列表一直转圈**：
  1. 检查 iPhone「设置 → LifePrism → 本地网络」开关是否开启；
  2. 检查 Windows Wi-Fi 网络配置是否为「专用网络（Private）」而非「公用网络（Public）」；
  3. 若路由器屏蔽组播，直接用「从剪贴板粘贴配对 JSON」填入 `https://<WindowsIP>:8443` 仍可直连。
- **报错 `TLS_PIN_MISMATCH`**：核对 `GET /api/v1/sync/host-info` 返回的 `tls_fingerprint`（即证书 **DER** 编码的 SHA-256；注意不要直接对 `.local/ios-test/tls/sync_host.crt` PEM 文本文件算 SHA-256，两者不同），或重新执行步骤 4 生成最新配对信息。
- **报错 `CLOCK_SKEW_TOO_LARGE`**：两端系统时间偏差超过 15 分钟，校准 Windows 与 iPhone 自动时间同步。
- **重复配对报错 `409 PEER_ALREADY_PAIRED`**：同一台 iPhone 在 Windows 侧已有活跃配对记录；先查出 `peer_id` 并吊销旧配对，再重新发起配对：
  ```pwsh
  $peers = Invoke-RestMethod -Uri "http://127.0.0.1:8765/api/v1/sync/pairing/peers" -Headers $headers
  $peers | Format-Table peer_id, peer_instance_id, display_name
  # Invoke-RestMethod -Method Delete -Uri "http://127.0.0.1:8765/api/v1/sync/pairing/peers/<peer_id>" -Headers $headers
  ```
- **7 天后 App 无法启动**：免费 Apple ID 开发签名每 7 天到期导致无法启动。保持相同的 Apple ID、Bundle ID 与签名身份直接用 Sideloadly / SideStore **覆盖重签安装**通常会保留本地数据；若先卸载再重装，本地沙盒数据库会被清除且新实例 ID 变化，需要吊销旧设备后重新配对。
- **定位疑难错误**：切到 iPhone App 的 **「日志」** Tab 点右上角 **「复制全部」**（保留最近 300 条），即可导出完整的 Bonjour/TLS/同步轨迹。

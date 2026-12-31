# S3 兼容服务商真实桶兼容性验收手册

本手册用于对真实对象存储服务商（**AWS S3、Cloudflare R2、阿里云 OSS、腾讯云 COS、自建 MinIO**）执行强制兼容性验收。本地回环 `FakeS3` 用于离线回归，服务商兼容性需另做真实桶验收。

## Windows 检测结果

- 更新后在原连接上重新执行“检测存储桶”。旧版只读结果保留到重新检测为止，修改配置后也需要重新检测。
- 基础写入、读取、版本和内容核验通过时，防覆盖能力缺失可继续建库与同步。客户端会先检查同名对象或版本，检查到写入之间仍可能有其他设备更改同一文件。避免同时建库、接管或用克隆的设备身份发布，保留本地备份。
- 分段读取、分片上传不可用时，相关附件传输可能失败。访问被拒、写入结果未知或回读不一致时，按提示排查后重新检测。
- 只读加入的设备仍然只能恢复。iOS 独立检测，Windows 检测结果不能代表 iOS 写入能力。

## 1. 必测项清单

1. **条件写与并发竞态**：`PutObject(If-None-Match: *)` 创建与 `412` 冲突、2 并发创建竞态仅 1 成功、`PutObject(If-Match)` 错 ETag 拒收与对 ETag 更新。
2. **分段条件创建**：`CreateMultipartUpload` → `UploadPart` → `ListParts` 分页续传 → `CompleteMultipartUpload(If-None-Match: *)` 首次成功、二次冲突拒绝（兼容 `412` 与 HTTP 200 内嵌 `<Error>`）。
3. **局部读取与 ETag 绑定**：`GetObject(Range, If-Match)` 严格返回 HTTP `206`、`Content-Range`、精确长度与匹配 `ETag`。
4. **特殊键名与大目录分页**：含空格/`+`/`%20`/中文键名读写，以及 `ListObjectsV2` 超过 1000 对象的跨页遍历。
5. **双端实桶互操作**：Windows（Python `BotocoreS3Client`）与 iOS（Swift `S3Client`）交叉读写同一测试前缀下的 `LPE2` / `LPB2` / Multipart 对象。

## 2. Windows（Python）执行命令

为目标服务商（`<PROVIDER>` 取 `AWS`、`R2`、`OSS`、`COS`、`MINIO`）设置临时环境变量后运行：

```powershell
$env:LIFEPRISM_LIVE_S3_MINIO_ENDPOINT = "https://minio.example.local:9000"
$env:LIFEPRISM_LIVE_S3_MINIO_REGION = "us-east-1"
$env:LIFEPRISM_LIVE_S3_MINIO_BUCKET = "lifeprism-verify"
$env:LIFEPRISM_LIVE_S3_MINIO_ACCESS_KEY = "<dedicated-test-ak>"
$env:LIFEPRISM_LIVE_S3_MINIO_SECRET_KEY = "<dedicated-test-sk>"
$env:LIFEPRISM_LIVE_S3_MINIO_ADDRESSING_STYLE = "path"
$env:LIFEPRISM_LIVE_S3_MINIO_FULL_BULK = "1"   # 可选：加测 >1000 键分页

cd backend
.\.venv\Scripts\pytest.exe -v tests/live/test_s3_provider_matrix.py -k MINIO
```

## 3. iOS / macOS（Swift）执行命令

在 Mac 端传入同样测试桶环境变量运行 Swift 实桶互操作测试：

```bash
LIFEPRISM_LIVE_S3_ENDPOINT="https://minio.example.local:9000" \
LIFEPRISM_LIVE_S3_REGION="us-east-1" \
LIFEPRISM_LIVE_S3_BUCKET="lifeprism-verify" \
LIFEPRISM_LIVE_S3_ACCESS_KEY="<dedicated-test-ak>" \
LIFEPRISM_LIVE_S3_SECRET_KEY="<dedicated-test-sk>" \
swift test --package-path ios/Packages/LifePrismCore --filter S3LiveProviderInteropTests
```

## 4. 放行门槛

- 仅使用专用隔离测试前缀/测试桶，**绝不使用真实用户备份桶**；
- 5 项必测均通过且清理完 `_probes/` 与 `live/` 临时对象后，方可在发布说明中将该服务商标记为「已验证支持写入同步」。

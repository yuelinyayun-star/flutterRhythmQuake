# RhythmQuake Rust 网关 (`rhythmquake_gateway`) 跨设备开发与部署全流程指南

本指南适用于在任何新开发设备（Windows / macOS / Linux）上从 GitHub 拉取代码、本地开发预览、运行测试、推送仓库，以及通过 SSH 连接到生产服务器（`<YOUR_SERVER_IP>`）拉取编译与部署上线的完整标准化流程。

---

## 一、 在新设备上初始化开发环境

### 1. 安装前置工具
在新电脑上确保已安装 **Git** 与 **Rust 工具链 (`rustup`)**：
- **Windows (PowerShell)**：
  ```powershell
  winget install --id Git.Git -e
  winget install --id Rustlang.Rustup -e
  ```
- **macOS / Linux**：
  ```bash
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
  ```

### 2. 从 GitHub 克隆仓库
- **方式 A：完整克隆整个项目（适合同时开发 Flutter 客户端与服务端）**
  ```bash
  git clone https://github.com/yuelinyayun-star/flutterRhythmQuake.git
  cd flutterRhythmQuake
  ```
- **方式 B：轻量稀疏检出（仅拉取网关与测试样本，几秒钟完成，适合只改 API 网关与面板）**
  ```bash
  git clone --filter=blob:none --sparse https://github.com/yuelinyayun-star/flutterRhythmQuake.git
  cd flutterRhythmQuake
  git sparse-checkout set server/rhythmquake_gateway server/kma_pews_relay/test_fixtures test/fixtures
  ```

---

## 二、 本地开发、UI 实时预览与单元测试

网关源码全部位于 `server/rhythmquake_gateway/` 目录：
- `src/main.rs`：HTTP / WebSocket 路由、鉴权与测试套件
- `src/state.rs`：全局状态机、KMA 轮询、SASMEX 双源单轮询协程与心跳广播
- `src/kma.rs`：韩国气象厅 PEWS 二进制解码与 `KMA-ST` 单调时钟
- `src/sasmex.rs`：墨西哥 SASNO Firestore / Sidesis Socket.IO / CAP XML 解析
- `src/proxy_monitor.rs`：Nginx 反向代理上游数据源定时健康探针
- `src/archive.rs`：离线后台线程有界 ZIP 证据归档器
- `src/interknot_ui.html`：公开状态瀑布流面板与需登录管理台前端单页代码（注意：`include_str!("interknot_ui.html")` 会在编译时内嵌进二进制，修改 HTML 后需重新 `cargo build` 或 `cargo run`）

### 1. 在本地启动服务并预览 UI
- **Windows (PowerShell)**：
  ```powershell
  cd server/rhythmquake_gateway
  $env:KMA_RELAY_HOST = '127.0.0.1'
  $env:KMA_RELAY_PORT = '18765'
  $env:RQ_ADMIN_TOKEN = 'local-dev-admin'
  cargo run
  ```
- **macOS / Linux (Bash / Zsh)**：
  ```bash
  cd server/rhythmquake_gateway
  KMA_RELAY_HOST=127.0.0.1 KMA_RELAY_PORT=18765 RQ_ADMIN_TOKEN=local-dev-admin cargo run
  ```
启动后在浏览器访问：
- **本地免登录状态面板**：`http://127.0.0.1:18765/interknot`（或 `/status`）
- **本地管理控制台**：`http://127.0.0.1:18765/admin`（输入本地测试密钥 `local-dev-admin` 解锁）

### 2. 运行完整单元测试与回归测试
每次修改完成后，必须先在本地跑通全部 7 项真实样本与端到端测试：
```bash
cd server/rhythmquake_gateway
cargo test -- --nocapture
```

---

## 三、 提交并安全推送至 GitHub

按照仓库协同规范，推送前必须先拉取核对远端 `origin/main` 最新提交，确认无冲突后再增量提交本次修改的文件：

```bash
cd flutterRhythmQuake
git fetch origin main
git status -s
git pull --rebase origin main

# 仅添加网关目录的改动
git add server/rhythmquake_gateway
git commit -m "Describe your gateway or UI changes"
git push origin main
```

---

## 四、 生产服务器（`<YOUR_SERVER_IP>`）拉取、编译与部署流程

> **重要规范**：严禁从外部直接散传编译好的二进制覆盖服务器；统一在服务器端从 Git 仓库 `git pull` 拉取最新代码，并在服务器本地执行 `cargo test --release && cargo build --release` 编译后重启服务。

### 1. 服务器目录与服务架构速查
| 项目 | 服务器路径 / 名称 | 说明 |
| :--- | :--- | :--- |
| **服务器地址** | `root@<YOUR_SERVER_IP>` (端口 `<SSH_PORT>`) | 生产 Ubuntu 24.04 服务器（实际 IP 与凭据在部署时由用户提供，切勿提交到仓库） |
| **Git 稀疏仓库目录** | `/opt/rhythmquake/repo` | 已配置 sparse-checkout 关联 GitHub `main` 分支 |
| **生产运行目录** | `/opt/rhythmquake/rhythmquake-gateway` | 存放编译好的生产二进制 `rhythmquake_gateway` |
| **环境变量与密钥配置** | `/etc/rhythmquake/kma-pews-relay.env` | 存放 `KMA_RELAY_HOST`、`KMA_RELAY_PORT`、`RQ_ADMIN_TOKEN` |
| **Systemd 服务名** | `rhythmquake-gateway.service` | 监听 `127.0.0.1:8765`，由 Nginx `ws.yuelinrhythm.top` 反代 |
| **KMA 异常归档目录** | `/var/lib/rhythmquake-kma-anomalies/outbox` | 对接 `kma-anomaly-upload.timer` 上传至 TG 云盘 |
| **SASMEX 归档目录** | `/var/lib/rhythmquake-sasmex-archive/outbox` | 对接 `sasmex-archive-upload.timer` 上传至 TG 云盘 |
| **双连接对照目录** | `/var/lib/rhythmquake-sasmex-compare` | 对接 `sasmex-compare-upload.timer` 上传至 TG 云盘 |

### 2. 登录服务器执行一键更新与部署
通过 SSH 登录服务器：
```bash
ssh root@<YOUR_SERVER_IP> -p <SSH_PORT>
```

在服务器上依次执行以下标准化更新脚本（如仓库为私有，将 `<GITHUB_PAT>` 替换为您的 GitHub Personal Access Token）：

```bash
set -e
export PATH="$HOME/.cargo/bin:$PATH"
REPO_DIR="/opt/rhythmquake/repo"
DEPLOY_DIR="/opt/rhythmquake/rhythmquake-gateway"

# 1. 拉取远端 main 最新代码
cd "$REPO_DIR"
# 如果私有仓库需要临时凭证，可执行：
# git remote set-url origin "https://<GITHUB_USERNAME>:<GITHUB_PAT>@github.com/yuelinyayun-star/flutterRhythmQuake.git"
git pull origin main
git remote set-url origin "https://github.com/yuelinyayun-star/flutterRhythmQuake.git"

# 2. 在服务器本地运行 Release 单元测试与编译
cd "$REPO_DIR/server/rhythmquake_gateway"
cargo test --release
cargo build --release

# 3. 安装新二进制并重启 systemd 服务
install -m 0755 target/release/rhythmquake_gateway "$DEPLOY_DIR/rhythmquake_gateway"
chown -R rhythmquake:rhythmquake "$DEPLOY_DIR"
systemctl restart rhythmquake-gateway.service

# 4. 等待 3 秒并执行健康检查与验收
sleep 3
systemctl status rhythmquake-gateway.service --no-pager
curl -s http://127.0.0.1:8765/health | python3 -m json.tool
curl -s http://127.0.0.1:8765/sasmex/health | python3 -m json.tool
```

---

## 五、 常用运维与排障命令

1. **查看或重置管理台密钥 (`RQ_ADMIN_TOKEN`)**：
   - 查看当前管理密钥：
     ```bash
     grep "^RQ_ADMIN_TOKEN=" /etc/rhythmquake/kma-pews-relay.env
     ```
   - 重新生成随机管理密钥并重启生效：
     ```bash
     sed -i '/^RQ_ADMIN_TOKEN=/d' /etc/rhythmquake/kma-pews-relay.env
     echo "RQ_ADMIN_TOKEN=ik-$(openssl rand -hex 16)" >> /etc/rhythmquake/kma-pews-relay.env
     systemctl restart rhythmquake-gateway.service
     grep "^RQ_ADMIN_TOKEN=" /etc/rhythmquake/kma-pews-relay.env
     ```
2. **查看网关实时运行日志**：
   ```bash
   journalctl -u rhythmquake-gateway.service -f
   ```
3. **单次实测官方 KMA 实时帧校时与解码（不启动端口监听）**：
   ```bash
   /opt/rhythmquake/rhythmquake-gateway/rhythmquake_gateway --check-once
   ```
4. **线上访问入口汇总**：
   - **免登录公开状态面板**：`https://ws.yuelinrhythm.top/interknot` 或 `https://ws.yuelinrhythm.top/status`
   - **需登录网关管理控制台**：`https://ws.yuelinrhythm.top/admin`
   - **KMA 测站 WebSocket**：`wss://ws.yuelinrhythm.top/kma-station`
   - **KMA 预警 WebSocket**：`wss://ws.yuelinrhythm.top/kma-eew`
   - **SASMEX 预警 WebSocket**：`wss://ws.yuelinrhythm.top/sasmex-eew`
   - **健康检查接口**：`https://ws.yuelinrhythm.top/health` 与 `https://ws.yuelinrhythm.top/sasmex/health`

## 六、JMA 完整回归与手动发布
从仓库根目录运行 `python server/rhythmquake_gateway/ops/fetch_jma_eew_official_fixtures.py`，
然后在网关目录运行 `cargo test --locked --release -- --include-ignored --nocapture`。
官方历史样本通过固定清单下载并核对 SHA-256，本地缓存不提交 GitHub。缺少样本时全量发布测试必须失败而不是跳过。
GitHub Actions 的 **Deploy RhythmQuake Rust gateway** 是 main 分支手动触发流程；沿用已配置 SSH 密码 secret、固定服务器指纹，由生产机执行上述测试和编译。它保持现有服务环境和鉴权配置，备份二进制并在本机启动/健康/鉴权校验失败时回滚。不要将历史电文送入线上实时流。

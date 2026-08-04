# macOS 本地部署 Hermes Agent

面向从 Git 克隆源码、想在本机跑起 Hermes 的用户。全程约 5 分钟。

## 一键部署

```bash
git clone https://github.com/NousResearch/hermes-agent.git
cd hermes-agent
./scripts/deploy-local.sh
```

脚本会依次完成：安装/定位 `uv` → 创建 Python 3.11 虚拟环境（系统没有 3.11 时由 uv 自动下载）
→ 安装 `.[all,dev]` → 从 `.env.example` 生成 `.env` → 把 `hermes` 命令软链到 `~/.local/bin`
→ 把 `~/.local/bin` 写入 shell 配置 → **启动一次验证安装真的能跑** → 运行 `hermes doctor`。

脚本是幂等的，可以反复执行。

```bash
./scripts/deploy-local.sh --check      # 只做体检，不改动任何东西
./scripts/deploy-local.sh --reinstall  # 删掉 venv 完全重装
```

部署完成后：

```bash
source ~/.zshrc   # macOS 默认是 zsh
hermes model      # 选择模型提供商并登录
hermes            # 开始对话
```

## 手动部署（等价步骤）

```bash
curl -LsSf https://astral.sh/uv/install.sh | sh
cd hermes-agent
uv venv venv --python 3.11
VIRTUAL_ENV="$PWD/venv" uv pip install -e ".[all,dev]"
cp -n .env.example .env
mkdir -p ~/.local/bin && ln -sf "$PWD/venv/bin/hermes" ~/.local/bin/hermes
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc && source ~/.zshrc
hermes --version && hermes doctor
```

## 常见失败原因

**1. `./hermes` 报 `ModuleNotFoundError: No module named 'dotenv'`**

仓库根目录的 `./hermes` 用的是 `#!/usr/bin/env python3`，也就是**系统 Python**，不走 venv。
正确入口是 `venv/bin/hermes`（`~/.local/bin/hermes` 软链指向它）。如果一定要用 `./hermes`，
先 `source venv/bin/activate`。

**2. `hermes: command not found`**

`~/.local/bin` 不在 PATH。执行 `source ~/.zshrc`，或确认该行已写入 `~/.zshrc`。

**3. `Package requires a different Python: 3.9.x not in '>=3.11'`**

macOS 自带 Python 3.9。必须显式指定版本：`uv venv venv --python 3.11`，
uv 会在系统没有 3.11 时自动下载一份托管版本。不要用 `python3 -m venv`。

**4. 某些依赖编译失败**

缺 Xcode Command Line Tools：`xcode-select --install`。

**5. 密钥配置好了但不生效**

Hermes 读的是 `~/.hermes/.env`，不是仓库里的 `.env`（后者只是模板副本）。确认路径：

```bash
hermes config path       # → ~/.hermes/config.yaml
hermes config env-path   # → ~/.hermes/.env
hermes config show
```

**6. Windows**

原生 Windows 不支持，需要在 [WSL2](https://learn.microsoft.com/zh-cn/windows/wsl/install) 里部署。

## 排查方法

任何一步失败时，`deploy-local.sh` 都会打印诊断块（系统版本、Python、uv、venv、PATH、磁盘）
并附上完整日志 `.deploy-local.log` 的最后 30 行。反馈问题时把这段贴出来即可。

```bash
./scripts/deploy-local.sh --check
tail -50 .deploy-local.log
```

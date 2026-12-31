# AGENTS.md

本文件面向在 gatewong 仓库里工作的 AI 助手和人类贡献者。先读 [README.md](README.md) 了解阶段交付，再读 [doc/architecture.md](doc/architecture.md) 了解设计取舍，编码规范见 [doc/开发规范.md](doc/开发规范.md)。

## 项目是什么

gatewong（网关王）是自用 AI 网关。运行边界是一个 Erlang/OTP release 加一个 PostgreSQL 库，Svelte 5 管理台打包进 release。调用方只使用 OpenAI 兼容的 Chat Completions 契约，网关按渠道协议翻译成上游的原生线格式（Chat Completions、Responses、Anthropic Messages、Gemini）。

## 常用命令

```sh
npm --prefix web ci                 # 安装前端依赖
./script/build-web.sh               # 构建前端到 priv/static
./script/check.sh                   # 格式 + 编译 + xref + dialyzer + eunit
HEX_OFFLINE=1 ./script/test-pg.sh   # 临时 PostgreSQL + 模拟上游 + Common Test
rebar3 as prod release              # 生产 release
rebar3 eunit --cover && rebar3 cover --verbose   # 覆盖率
```

`tools/reconcile` 是独立的 OCaml 工具，用 `dune build` 和 `dune runtest` 验证，不依赖 Erlang 工具链。

## 代码地图

| 目录 | 职责 |
|---|---|
| `src/http` | `gw_router` 路由表、`gw_http` 监听与探针、`gw_pipeline` 每请求流水线、`gw_stream` SSE 读写翻译、`gw_cache` 静态资源缓存头 |
| `src/config` | 快照与数据库连接池；目录读写拆为 `gw_catalog`（门面与探测）、`gw_catalog_read`、`gw_catalog_write`、`gw_catalog_util` |
| `src/routing` | 选路、限流、熔断 |
| `src/providers` | 上游连接与协议适配器 `gw_provider_*` |
| `src/billing` | 用量归一化、计价、账本、预算、报表 |
| `src/jobs` | 后台任务与孤儿尝试修复 |
| `src/auth` | eadm 会话与访问密钥鉴权 |
| `apps/gw_model_client` | 独立 OTP 应用，Gun 上的 SSE 客户端 |
| `priv/migrations` | 顺序迁移 `NNN_*.sql` |
| `web/src` | Svelte 5 管理台 |
| `tools/reconcile` | 独立 OCaml 对账 CLI |

## 必须遵守的约束

- 模块统一 `gw_` 前缀；新模块放进 `rebar.config` 已声明的 `src_dirs`。
- 数据库访问只走 `gw_db`（连接池 + 短事务）。流式生成期间不占连接。
- 配置通过 `gatewong.snapshot` 单条原子替换；请求只读 ETS 快照，不查库。
- 金额用整数定点，每项半偶舍入到 8 位小数；禁止浮点。
- 时间存 `timestamptz`，业务日按 `Asia/Shanghai` 计算。
- 迁移按序号应用；改动表结构时同步更新 `script/test-pg.sh` 的授权语句和 `docker-compose.yml`。
- 参考价（别名策略，每请求最多一次）与采购价（每次尝试）分开记账，不叠加。
- 上游协议差异集中在 `gw_provider_*`，不要让流水线出现协议分支。
- 默认不记录正文、附件、Authorization、Cookie 或上游原始错误体。

## 不要做

- 不要为了省几行代码引入新的运行时依赖；`rebar.lock` 已固定版本。
- 不要把整条请求交给单个 gen_server。
- 不要在两个语言里维护两套在线费率规则；OCaml 只做离线对账。
- 不要提交 `_build/`、`web/node_modules/`、`priv/static/`。

## 提交前

`./script/check.sh`（格式、编译、xref、dialyzer、eunit）与 `HEX_OFFLINE=1 ./script/test-pg.sh` 必须全绿；改了 `tools/reconcile` 还要跑 `dune runtest`。

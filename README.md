# gatewong
网关王

[自用 AI 网关架构设计](doc/architecture.md) · [开发规范](doc/开发规范.md) · [部署](doc/部署.md) · [AGENTS.md](AGENTS.md)

数据库表分业务表、流水表、关联表三类：业务表用 `char(12)` 序列主键（大写前缀）并带七个运维字段，流水表用 `bigint` 自增主键加 `inserttime`，关联表用复合自然键；约束与索引显式命名，每张表和每个列都有中文备注。完整规范见 [开发规范](doc/开发规范.md)。

## 可选的 PostgreSQL 结构检查工具

本地 MCP 客户端选择 stdio，以仓库内的 `script/eadm_mcp.escript` 绝对路径作为启动命令。需要 OTP 27+、PATH 中的 psql。通过客户端环境设置 PGHOST、PGPORT、PGDATABASE、PGUSER、PGSSLMODE=verify-full、PGSSLROOTCERT 和 PGPASSFILE。口令文件置于仓库外，权限 0600，使用最小权限账号。

唯一工具 `eadm_schema` 不接受参数。返回当前账号可见的 eadm_user、eadm_role、eadm_userrole、vi_userpermission 的 schema、表名、列名、类型、列 SELECT 权限，以竖线分隔。不可见的列可能缺失。工具不读取用户行，不开放任意 SQL，不需要部署到公网。网关运行时通过 epgsql 直接连接 PostgreSQL。

## P1 工程初始化

开发环境需要 Erlang/OTP 28.0.1 或更新版、rebar3 3.26、Node.js 22.12+ 和 PostgreSQL 客户端、服务端工具。默认监听 `127.0.0.1:8080`，可在 `config/sys.config` 调整。

```sh
npm --prefix web ci
./script/build-web.sh
rebar3 compile
rebar3 eunit
./script/test-pg.sh
rebar3 as prod release
_build/prod/rel/gatewong/bin/gatewong foreground
```

`script/test-pg.sh` 创建并清理临时 PostgreSQL 集群，通过私有 Unix socket 运行 Common Test。可用 `PG_BIN` 覆盖 PostgreSQL 工具目录。测试覆盖首份快照、版本刷新、快照查询故障和恢复，以及 HTTP 与静态资源入口。

- [管理台](http://127.0.0.1:8080/admin/)显示网关就绪状态。
- [存活探针](http://127.0.0.1:8080/health)在 HTTP 可用时返回 200。
- [就绪探针](http://127.0.0.1:8080/ready)在数据库可用且读到有效快照后返回 200，其余情况返回 503。

新库用迁移账号执行 `./script/db.sh up`，已有库先按 [P16 部署说明](doc/部署.md#6-升级与恢复p16) 备份并确认版本。给独立运行账号授予 `gatewong` schema 的 `USAGE` 和 `gatewong.snapshot` 的 `SELECT`。运行时通过 `PGHOST`、`PGPORT`、`PGDATABASE`、`PGUSER`、`PGPASSWORD` 配置连接。默认启用 `PGSSLMODE=verify-full`，需提供 `PGSSLROOTCERT`。本机测试可显式设置 `PGSSLMODE=disable`，Unix socket 连接将 `PGHOST` 设为 socket 目录。

`docker compose up -d postgres` 可启动独立开发数据库，需要设置 `GW_DEV_PG_PASSWORD`。首次初始化时自动执行全部迁移。开发库映射到本机 55432，运行账号按上述步骤单独创建。

## P2 eadm 管理会话

连接包含 eadm 身份表的 PostgreSQL 库。运行账号需要 `gatewong.admin_sessions` 的 `SELECT`、`INSERT` 和 `DELETE` 权限，以及 eadm schema 的 `USAGE` 和以下列的 `SELECT` 权限。

| 表 | 授权列 |
|---|---|
| `eadm_user` | `id, tenantid, loginname, username, passwd, userstatus, deleted` |
| `eadm_userrole` | `userid, roleid, deleted` |
| `eadm_role` | `id, rolestatus, deleted` |

| 环境变量 | 值 |
|---|---|
| `GW_EADM_SCHEMA` | 身份表所在 schema，默认 `public` |
| `GW_EADM_TENANT` | 12 字符的 eadm 租户 ID |
| `GW_EADM_SECRET_KEY` | 通过部署环境注入的 eadm `nova.secret_key` |
| `GW_EADM_ADMIN_ROLES` | 逗号分隔的管理员角色 ID |
| `GW_EADM_READONLY_ROLES` | 逗号分隔的只读角色 ID |

管理台通过同源 HTTPS 使用会话 Cookie。可由 TLS 反向代理转发到 Cowboy。会话有效期为 8 小时，角色和账号状态在每次会话鉴权时重查，多角色取较高权限。

- `POST /api/admin/login` 接受 JSON `loginname` 和 `password`，设置会话 Cookie，并返回用户、角色和 CSRF 令牌。
- `GET /api/admin/session` 获取当前用户、角色和 CSRF 令牌。
- `POST /api/admin/logout` 要求 `X-CSRF-Token`，撤销会话并清除 Cookie。

已有 Docker 开发卷同样需要手动执行 P2 迁移。临时 PostgreSQL 测试会独立创建最小 eadm 表夹具，并使用列级权限运行网关。

## P3 渠道、探测和模型别名

完成迁移 `003` 后，按 `priv/db/grants.sql` 中的授权语句为运行账号授予目录表、视图、审计写入和快照更新权限。

- `GW_CHANNEL_KEYS` 是以版本为键的 JSON 对象，值为 Base64 编码的 32 字节 AES 主密钥。`GW_CHANNEL_KEY_VERSION` 选择新写入使用的版本，默认 1。密钥通过部署环境注入。保留仍有渠道使用的旧版本，直至重新保存这些渠道的密钥。
- `GW_UPSTREAM_ORIGINS` 接受逗号分隔的公网 HTTPS origin，如 `https://api.example.com`。`GW_PRIVATE_UPSTREAM_ORIGINS` 单独允许受信的内网 origin 和本机模拟上游。配置项使用小写主机名，默认端口省略，origin 不带路径。探测验证 TLS、固定连接到已检查的地址，不跟随重定向。
- 用 eadm 管理员登录 `/admin/`，添加供应商和渠道，探测 `GET /v1/models` 成功后启用渠道。添加上游模型，再为别名配置优先级和权重，保存并发布草稿。只读会话可以查看配置和修订。管理写操作要求 CSRF 令牌。
- 地址或密钥变更会使当前验证失效，并从可用快照移除该渠道。已发布修订保留原候选配置。停用前可查发布引用，若停用会使某个别名失去最后一条可用线路，接口返回受影响别名并拒绝操作。
- 渠道 API 位于 `/api/admin/providers`、`/api/admin/channels`，渠道子资源包括 `models`、`test`、`activate`、`references` 和 `disable`。别名 API 位于 `/api/admin/aliases`，子资源包括 `routes`、`simulate`、`publish`、`revisions` 和 `disable`。

`script/test-pg.sh` 启动临时 PostgreSQL 和模拟上游，覆盖鉴权、探测、版本失效、发布与快照刷新。

## P4 访问密钥与模型列表

本阶段需要迁移 `004`。运行账号需要 `gatewong.api_keys` 的 SELECT、INSERT、UPDATE，`gatewong.key_aliases` 的 SELECT、INSERT、DELETE，以及 `gatewong.key_details` 的 SELECT。

管理员在访问密钥区搜索当前租户的有效 eadm 用户，填写项目、可选到期时间并选择已发布别名。创建和轮换时仅返回一次完整的 `gw_` 密钥。轮换继承所有者、授权和有效期，原密钥立即失效。撤销后不可轮换。

- `GET /api/admin/users?q=...` 按登录名或姓名搜索，最多返回 30 项。
- `POST /api/admin/keys` 接收 `owner_id`、`project`、`alias_ids` 和可选 RFC 3339 时间 `expires_at`。GET 可查列表和 `/keys/:id` 详情。
- `PUT /api/admin/keys/:id/aliases` 用 `alias_ids` 完整替换授权，空数组清除全部授权。轮换和撤销分别调用 POST 子路径 `rotate` 和 `revoke`。
- `GET /v1/models` 使用 `Authorization: Bearer gw_…`。每次请求检查密钥、租户和所有者状态，仅列出获授权且有可用线路的已发布别名。有效密钥无可见模型时返回空列表，无效密钥返回 401。

## P5 Chat Completions

完成迁移 `005` 后，给运行账号授予 `gatewong.requests`、`gatewong.attempts` 的 SELECT、INSERT、UPDATE。测试脚本会自动应用迁移。

`POST /v1/chat/completions` 使用与模型列表相同的 Bearer Key。请求使用已授权别名和文本消息。按优先级和权重选择已发布线路，多次尝试共享 120 秒上游等待期限。请求上限 1 MiB，普通响应上限 8 MiB，单个 SSE 事件上限 1 MiB。流式调用可传入 `stream_options.include_usage=true` 请求用量尾帧。用量缺失时数据库保留 NULL。响应头 `x-request-id` 对应请求记录。

```sh
curl -N http://127.0.0.1:8080/v1/chat/completions \
  -H "Authorization: Bearer $GW_API_KEY" \
  -H 'Content-Type: application/json' \
  -d '{"model":"code-fast","messages":[{"role":"user","content":"你好"}],"stream":true,"stream_options":{"include_usage":true}}'
```

模型客户端位于 `apps/gw_model_client`，由 rebar3 作为本地 OTP 应用编译。网关负责授权、地址校验、凭据解密和数据库收尾。

## P6 分时计价与结算

本阶段需要迁移 `006`。运行账号需要三张价格表和 `cost_entries` 的 SELECT、INSERT，`cost_details` 的 SELECT，以及 `channel_models.price_policy_id` 的 UPDATE。具体授权见 `priv/db/grants.sql`。

在管理台创建策略，发布版本后将采购策略绑定到渠道模型，将参考策略绑定到别名。单价按每百万 Token 的货币金额输入，使用最多八位小数的非负十进制字符串。默认时区 Asia/Shanghai。每个日期组都须完整覆盖 [0, 1440)，跨午夜拆行。WORKDAY、WEEKEND 优先于 ALL。

- `POST /api/admin/price-policies` 接受 `name`。在 `/api/admin/price-policies/:id/versions` 用 GET 查看历史或 POST 发布版本。版本包含 `currency`、可选 `timezone`、可选 RFC 3339 `effective_at` 和 `periods`。省略生效时间时立即生效。
- 时段包含 `day_type`、整数 `start_min` 和 `end_min`、`input_price`、`output_price`。可选 `cache_read_price`、`cache_write_price`、`reasoning_price`。缓存与推理按已计入输入、输出总量的子项处理。
- PUT 到 `/api/admin/channel-models/:id/price-policy` 或 `/api/admin/aliases/:id/price-policy`，传入 `policy_id`，传 null 解除绑定。
- GET `/api/admin/costs` 返回最近 200 条费用，GET `/api/admin/requests/:id/costs` 查看指定请求。采购与参考费用分列，各币种独立。请求准入时冻结版本、时段和费率，单项按半偶舍入到八位小数。
- 流式请求默认向上游请求 usage，显式设置 `stream_options.include_usage=false` 可关闭。累计 usage 覆盖同名字段，显式 usage_delta 累加。用量不足或缺价时金额为 null，订阅渠道的采购费用标为 SUBSCRIPTION。中断且有完整用量和价格时标为 PENDING_REVIEW。

## P7 加权路由、换线和熔断

本阶段需要迁移 `007`。按优先级从小到大分组，组内按正整数权重无放回抽取。管理台查看草稿时模拟一次候选顺序，跳过熔断中的线路。

每个请求最多尝试两次。连接建立失败或上游明确返回 HTTP 429 时可尝试下一条线路。Retry-After 支持秒数与 HTTP 日期。请求发出后结果未知、参数错误或 SSE 已提交时终止本次调用。401 和 403 触发告警并隔离渠道 30 秒。

熔断统计保存在当前节点内存中，按渠道、渠道模型及配置版本区分。最近 60 秒至少 10 次且失败率达到 50% 时熔断 30 秒，冷却后放行单次探测。重启会清空统计。

请求准入时冻结各候选的采购价格。换线时在同一事务中结算前一次尝试并创建下一次尝试。每次尝试独立记录采购费用，失败且收到完整用量的费用待核对。参考费用只随最终尝试记录一次。按请求 ID 查询费用时可查看尝试序号、状态和失败原因。

## P8 限流和月度采购预算

本阶段需要迁移 `008`。运行账号需对 `gatewong.key_limits`、`budget_rules`、`budget_buckets` 和 `reservations` 具有 SELECT、INSERT、UPDATE，对 `budget_status` 具有 SELECT，对 `channel_models.capabilities` 具有 UPDATE。授权示例见 `priv/db/grants.sql`。

在管理台展开访问密钥的“限流与月度预算”。限流和预算以 Key ID 为主体，轮换密钥沿用已有额度。管理接口沿用 eadm 会话，修改要求管理员和 CSRF。

- GET 或 PUT `/api/admin/keys/:id/limits`。PUT 完整提交非负整数 `rpm`、`tpm`、`concurrency`，0 表示不限。RPM 统计最近 60 秒的准入次数，换线沿用同一次准入。TPM 包含在途预估量及最近 60 秒完成的 Token 数，换线时重新检查。缺少可靠上界时按已知上界预估，最低预占 1 Token，实际用量可能超过预估。进程退出自动释放并发名额。节点重启清空短期计数。
- GET 或 PUT `/api/admin/keys/:id/budgets`。每次 PUT 提交一个币种，例如 `{"currency":"CNY","mode":"hard","ceiling":"50.00000000"}`。按上海时区自然月继承规则，按实际采购币种分账。soft 记录超限并继续放行，hard 在预留超限时返回 429，off 停止新预留。调整上限保留当月已用和在途预留。仅统计启用规则后进入预算的尝试。
- 在渠道模型上配置供应商保证的输入上界和默认输出上界，重新发布别名生效。也可用 PUT `/api/admin/channel-models/:id/token-bounds` 替换 `input_token_bound` 和 `output_token_bound`。请求指定的输出上限优先。硬预算要求可靠上界和已生效的采购价，各候选采购币种均需配置规则。订阅渠道不占按量预算。
- PostgreSQL 在发出每次尝试前原子检查已用、预留和本次上界，换线与前一次结算共用事务。已知费用按实际金额入账，明确无费用的拒绝释放预留。断流有完整用量时按待核对金额结算，费用未知时保留 review 预留，需根据上游账单核对。并发名额独立释放。

## P9 别名回滚和采购账单核对

完成迁移 `009` 后，为运行账号授予 corrections 表 SELECT、INSERT 及 reconciliation、reviewed_costs 视图 SELECT，见 `priv/db/grants.sql`。管理端沿用 eadm 会话，写操作需要管理员和 CSRF 校验。

- POST `/api/admin/aliases/:id/rollback` 提交 `{"revision":2}`。从该别名历史快照取线路和权重，仅保留当前已启用且通过当前配置探测的渠道。无可用线路返回 409。成功时发布新修订并记录 source_revision，草稿和旧请求保持不变。回滚不会修改渠道状态或价格策略。
- GET `/api/admin/reconciliation` 返回当前租户最多 200 条采购核对记录，待核对优先。断流有用量时保留暂计金额，无用量时金额未知。超过 5 分钟仍未收尾的尝试也可人工核对，正常转发总时限为 120 秒。请按渠道模型、时间和上游账单确认，系统不会重发请求或自动清零。
- POST `/api/admin/requests/:id/reconcile` 提交 `{"seq":1,"amount":"0.01000000","currency":"CNY","evidence":"statement-123"}`。evidence 只填上游账单或请求编号，最多 100 位，使用英文、数字或 `_./:-`。金额为确认的采购总额，最多 8 位小数，仅确认无费用时填零。每次尝试允许一次确认，重复提交相同金额、币种和凭据返回原结果，冲突返回 409。
- 核对锁定尝试，追加冲正及审计记录。按原币种、原账期释放 held 或 review 预留，已入账的暂计费用只调整差额。未纳入预算的尝试不追补预算。费用接口保留原金额和状态，采购成本优先取 confirmed_amount 和 confirmed_currency，参考价不变。

## P10 运营概览、调用日志与费用统计

完成迁移 `010` 后，运行账号需对 `gatewong.operation_attempts` 有 SELECT 权限。新建开发库和临时测试库自动应用。以下 GET 接口沿用 eadm 管理员或只读会话，仅查询当前租户。

- `/api/admin/overview` 返回请求数、尝试数、成功率（百分数）、首字 P95、样本量、已知 Token、缺失用量次数及分币种采购统计。
- `/api/admin/requests` 按请求开始时间倒序分页。`/api/admin/requests/:id` 返回各次尝试的线路、失败原因、用量来源、原始计价明细和核对后的金额，不返回提示词、响应正文或密钥。
- `/api/admin/costs/summary?group_by=channel` 按 channel、user、key、alias 或 date 分组，各币种独立统计。带统计参数的 `/api/admin/costs` 同样返回聚合结果，不带参数保留最近 200 条原始明细。管理台可将当前条件下的分组导出为 JSONL，省略名称，非日期分组只保留标识末 8 位。
- 概览和列表支持 `date=2026-01-01&to=2026-01-07`，按请求开始时的上海自然日计算，含首尾，最长 31 天。默认当日，省略 to 时只查起始日。可附加 key_id、owner_id、alias_id、request_id、status 精确筛选。列表接受 page（从 1 开始）、page_size（默认 25，最多 200），返回 total 和 items。

请求按 ID 去重，成功率为 completed 请求数除以全部请求数。每个请求取最早记录的非空 SSE 内容延迟，含换线等待，使用 PostgreSQL percentile_cont(0.95) 线性插值。普通响应和无首字样本不参与，空样本返回 null。Token 累加各次尝试已知总量，缺失时尝试用输入加输出，不重复计算缓存和推理子项。

采购成本按尝试计入，参考价不参与。confirmed_amount 取已核对金额或原 PRICED 金额，冲正回到原请求日期。pending_count 对应 P9 未核对尝试，pending_amount 只合计其中已知金额，unknown_count 单列金额未知笔数。无金额返回 null，核实无费用返回零。换线时同一请求可落在多个渠道或币种中，不能将各组请求数相加作为总请求数。

## P11 后台任务、定时探测与运营日报

启动新版前需完成迁移 `011`。运行账号需要 jobs 表 SELECT、INSERT、UPDATE、DELETE，daily_reports 表 SELECT、INSERT、UPDATE，以及原有 channels 读写权限（包括新增的 probe_until）。即使关闭本节点调度，跨日结算和冲正触发器仍需 jobs 写权限。授权和临时数据库示例见 `priv/db/grants.sql`。

- 网关监督树默认启动调度进程，沿用 GW_EADM_TENANT。需要单独部署工作节点时，可以在其他节点的 sys.config 中给 gatewong 增加 `{jobs_enabled, false}`。各实例使用 PostgreSQL 时间和业务唯一键，每 20 秒安排任务。每个工作进程串行执行，空闲时每秒查一次。
- 领取使用 FOR UPDATE SKIP LOCKED，每次生成独立令牌，租约 30 秒。探测和报表聚合在领取事务之外执行。提交时复查令牌和期限，业务结果与任务终态一起提交。失败后分别等待 10 秒、20 秒，最多领取 3 次，超时重领计入次数。工作进程退出后由其他实例在租约到期后接手。外部 GET 探测可能重复，任务不会重发模型调用。
- 每个 5 分钟时间段为已启用且验证版本匹配的渠道安排一次 GET /v1/models，同一配置版本只允许一个待执行或执行中的探测。失败触发 30 秒共享冷却，随快照同步到各实例。探测不改变启停状态和已发布修订，不清除调用链上的 Retry-After。过期配置、停用渠道和失效租约的结果不会写回。已结束的探测任务保留 7 天。
- 首次启动生成上海时间昨日的日报。后续按最近调度日期补齐，最多回补最近 31 天。日报复用 P10 概览的统计口径，按租户和日期唯一。跨日收尾和历史账单冲正会重新排队计算原请求日期，内容未变时保留生成时间。日报保存在本地 PostgreSQL，不向外发送。
- 管理台展开“运营日报与后台任务”查看结果。管理员和只读角色可访问 GET `/api/admin/daily-reports`（最近 31 份，job_state 标明是否正在重算）和 GET `/api/admin/jobs`（最近 100 条，支持 state=queued、running、done、failed）。任务列表不返回租约令牌、上游密钥或原始响应。
- 运行 `HEX_OFFLINE=1 ./script/test-pg.sh` 可验证临时 PostgreSQL、模拟上游、租约过期重领、失败重试、日报重算，并启动两个独立 Erlang 虚拟机竞争同一份日报任务。

## P12 账单导入与修复任务

本阶段需要迁移 `012`。运行账号需要 `gatewong.statement_lines` 的 SELECT、INSERT，`gatewong.repair_queue` 的 SELECT，以及 `gatewong.jobs` 的 DELETE，授权示例见 `priv/db/grants.sql`。迁移把 jobs 的 kind 扩展到 `repair`，新增 `statement_lines` 表和 `repair_queue` 视图。

- POST `/api/admin/requests/:id/statement` 接收 `seq`、`channel_id`、`currency`、`amount` 和 `evidence`。`channel_id` 必须属于该尝试的渠道模型，币种须与尝试已确认的币种一致。导入只写入 `statement_lines` 并记审计，不直接改预算；重复提交相同金额、币种和凭据返回原结果，冲突返回 409，已确认的尝试拒绝再次导入。
- 调度进程按 20 秒安排 `repair` 任务，`repair_queue` 汇集三类待修尝试：超过 5 分钟仍未收尾的孤儿尝试、处于 `held`/`review` 且已有冲正或已知费用的预留，以及尚无冲正的账单行。没有冲正、已知费用或明确拒绝原因的 `review` 预留保持休眠。
- 修复任务领取后按尝试锁逐条处理：先按中断收尾孤儿尝试并写 `NO_USAGE` 费用，再把账单行追加为冲正、调整预算并关闭残留尝试，最后写 `repair_attempt` 审计。同一尝试的重复处理幂等，不会二次累计。
- 跨日收尾和账单冲正会重新排队计算原请求日期：`correction_report` 在插入冲正时触发，`late_attempt_report` 在尝试首次写入 `finished_at` 时触发，两者都按请求开始时间所在的上海自然日判断，只有早于当日才重排日报，内容未变时保留生成时间。
- `script/test-pg.sh` 覆盖孤儿尝试收尾、账单导入的幂等与冲突、冲正后的预算调整，以及跨日日报重排。

## P13 供应商原生协议

渠道的 `protocol` 决定上游线格式，网关对调用方始终只暴露 Chat Completions。`priv/migrations/013_protocols.sql` 把 protocol 白名单扩展到 `openai_compatible`、`openai_responses`、`anthropic_messages` 和 `gemini`，并给 attempts 增加 `upstream_request_id`。

- 适配器位于 `src/providers/gw_provider_*.erl`，实现 `gw_provider` behaviour：`encode/3` 把 Chat Completions 请求翻译成供应商的路径、请求体和鉴权头，`decode/2` 把非流式响应翻回 Chat Completions，`event/2` 把 SSE 事件翻成 Chat Completions 事件，`{stop, Events}` 表示供应商已结束流。
- 调用方传入但供应商无法表达的字段（例如 Responses 的 `stop`、`seed` 和惩罚项）返回 400 `unsupported_parameter`，不静默丢弃；该错误不计入熔断。
- Anthropic 的 system/developer 消息合并为顶层 `system`，请求和渠道都未指定输出上限时按 4096 兜底；Gemini 的模型放在路径里，system 消息变成 `systemInstruction`，每个分片都带累计 usageMetadata。
- 渠道探测按协议走各自的 `/models` 路径和鉴权头；`base_url` 已带版本段时不会重复拼接。
- 每次尝试把供应商响应头里的请求号记入 `attempts.upstream_request_id`，供离线对账使用。
- `rebar3 eunit` 覆盖四个适配器的编码、解码和事件翻译；`script/test-pg.sh` 用模拟上游分别验证 Anthropic Messages、OpenAI Responses 和 Gemini 三条渠道的流式与非流式调用。

## 离线对账工具

`tools/reconcile` 是独立的 OCaml/dune CLI，只在开发机运行，不进入运行镜像，也不连接生产库。它读取脱敏的渠道账单 CSV 和网关成本 JSONL，按渠道、币种和上游请求号匹配，输出漏单、重复、金额差异和无法匹配项；缺少请求号时只做账期汇总。金额按 10^8 定点整数处理，输入不含密钥、提示词或口令。

- 账单 CSV 表头为 `channel,currency,request_ref,amount`，`request_ref` 可为空；成本 JSONL 每行一个对象，含 `channel`、`currency`、`request_ref`、`amount`、`day`，可选 `request_id` 和 `seq`。
- `dune exec reconcile -- --statement statement.csv --gateway costs.jsonl`，退出码 0 表示无差异，1 表示发现差异，2 表示用法或解析错误；`--json` 输出结构化结果。
- `dune runtest` 覆盖定点解析、匹配器和端到端样例；CI 独立运行，不依赖 Erlang 工具链。


## P14 原生协议计费和预算一致性

- 流式事件按字段合并累计用量，重复的累计尾帧不会重复收费。Anthropic 的输入、缓存读写与后续输出合并后计费。缺失字段保留未知，只有明确返回的零值才作为零处理。按量调用缺少完整用量时记 NO_USAGE，费用为 null，需要核对的预留保持 review。
- 每次尝试优先采用请求指定的 max_tokens 或 max_completion_tokens，两者不能同时指定。未指定时使用已发布候选的 output_token_bound。该值同步用于限流、预算预留和上游请求。换线时使用新候选的配置。硬预算仍要求输入和输出上界均可确定。
- 路由在预留前排除不支持请求参数的协议。全部候选都不支持时返回 400，不占用预算。
- 管理台可选择渠道协议。PATCH 省略 protocol 时保持原值，显式变更协议会使旧验证失效，需要重新探测和启用。
- 不需要数据库迁移。历史账单不会自动改写，旧版本产生的差异需按上游账单核对。

## P15 数据库连接池隔离和恢复

每个网关实例使用独立的 Poolboy 连接池，按需建连，禁用溢出。各池共用原来的 PostgreSQL 地址和运行账号。无需数据库迁移。

| 业务池 | 默认连接数 | 用途 | 满载行为 |
|---|---:|---|---|
| online | 6 | 密钥鉴权、限流配置、准入和首次预算预留 | 最多等待 200 ms，取不到连接拒绝新调用 |
| settlement | 2 | 已准入请求的换线事务与费用结算 | 最多等待 750 ms，收尾保留原有幂等重试 |
| admin | 2 | eadm 会话、管理读写、运营查询 | 不排队，繁忙时返回 503 |
| jobs | 2 | 后台调度、巡检、日报、账单修复 | 不排队，交给后续轮询、重试或租约重领 |
| snapshot | 1 | 配置版本、别名与渠道冷却刷新 | 不排队，保留未过期的 ETS 快照 |

- 每实例默认最多 13 条池内连接，另有 1 条 LISTEN 专用连接。通过 PostgreSQL 的 application_name 区分 gatewong_online、gatewong_settlement、gatewong_admin、gatewong_jobs、gatewong_snapshot 和 gatewong_listener。配置示例见 [部署说明](doc/部署.md)。
- 快照每秒刷新。刷新池繁忙不清除旧快照，也不延长其 5 秒有效期。未加载、过期或检测到数据库查询失败时，/ready 返回 503。在线池满时 /ready 仍可能返回 200，实际调用必须通过数据库鉴权与预算准入。
- 连接退出后按需重连。通用数据库访问层不自动重放写事务。收尾按原请求 ID 和尝试序号重试，不重发模型请求。持续故障留下的未结尝试由 P12 扫描处理。
- 本地运行 `GW_STRESS_ROUNDS=20 HEX_OFFLINE=1 ./script/test-pg.sh`。默认 5 轮，可设 1 到 100 轮。每轮同时发起 6 次普通调用与 6 次 SSE 调用。首轮用 PostgreSQL 咨询锁阻塞管理和后台 SQL，后续轮次直接占满两池。用例核对成功请求、采购费用、预算支出和预留余额，并在 Common Test 的 catalog_lifecycle 日志输出端到端延迟。另测快照过期、数据库连接中断、重新连接与重复结算。

## P16 数据库版本与备份恢复

在源码目录用独立迁移账号运行 [script/db.sh](script/db.sh)，显式设置 `PGHOST`、`PGUSER`、`PGDATABASE`。应用进程不执行迁移。新库用 `up` 初始化，已有库先备份。未登记且主键已是现行格式的旧库需要 `baseline N` 核对结构并登记已完成的版本。N 是 SQL 文件序号，与开发阶段编号无关。

- `status` 核对本地 SHA-256 清单、数据库历史和待执行版本。`verify` 还校验已登记版本的实际结构。待升级版本显示为 `pending`。
- `up [N]` 持事务级互斥锁，只执行缺少的后续版本。DDL、版本记录和最终结构校验在同一事务内完成。拒绝降级。
- `backup DIR` 创建新目录。`restore DIR` 只允许恢复到没有 `gatewong` schema 的库。未登记的旧备份使用 `restore DIR N`。范围、密钥和权限见[部署说明](doc/部署.md#6-升级与恢复p16)。
- 新增迁移须按序号追加，保持首行 `BEGIN;`、末行 `COMMIT;`，内部不切换事务。对象名使用 `gatewong.` 前缀，以便在隔离 schema 中重建对照结构。只追加新文件的摘要，例如在 `priv/migrations` 下执行 `shasum -a 256 015_example.sql >> SHA256SUMS`，提交前审核清单差异。
- `./script/test-pg.sh` 自动验证旧库接管、并发升级、回滚、篡改检测，以及模拟上游调用后全表数据和序列的恢复。

## P17 早期文本主键迁移

早期文本主键库（012、013）使用 `./script/db.sh migrate-text 运行角色 [旧库备份目录]`。推荐先在新库从备份演练，详见[迁移操作与核对](doc/部署.md#9-早期文本主键迁移p17)。现行主键库仍用 `up`，014 仅新增受限的 `gatewong.legacy_ids` 对照表。

迁移复用 `gw_upstream` 解密和重新加密渠道凭证，转换业务主键、请求号、外键、历史候选和冻结价格，重新生成快照。保留审计原始详情、外部账单证据和厂商请求号。历史审计与旧日志可按表名、旧 ID 查询新 ID。

## P18 旧库预检、隔离演练和迁移核对

针对 P17 支持的 012、013 文本主键库，先按[部署说明](doc/部署.md#10-迁移预检演练与核对p18)准备密钥、角色和同一实例上的空演练库。以下命令在源码目录运行，`PGDATABASE` 指向旧库。

```sh
rebar3 compile
./script/db.sh preflight-text "$HOME/gatewong-before.tsv"
./script/db.sh rehearse-text user_gw gatewong_scratch
```

预检核对结构、密钥、关联、账单和预算。演练只用 `pg_dump` 读取源库，在独立库中完成恢复、转换、核对和授权后回滚。正式迁移仍使用 `migrate-text`，提交前自动核对 25 张旧表的业务数据。切换流量前将 `PGDATABASE` 指向迁移目标，运行 `./script/db.sh check-text "$HOME/gatewong-before.tsv"` 与停写后的预检报告比对。

## P19 停写切换、回滚与业务验收

针对 012、013 文本主键库，需要在同一数据库保留原表并允许放行前回切时，使用 [切换流程](doc/部署.md#11-旧库切换回滚与业务验收p19)。先完成 P18 演练，停止所有应用实例和写入任务，重新预检并备份。不要先运行会直接提交迁移的 `migrate-text`。

| 命令（`./script/db.sh`） | 作用 |
|---|---|
| `cutover-text RUNTIME REPORT` | 独占旧表、比对停写报告，切换并冻结新旧两套表 |
| `cutover-status` | 查看切换状态和验收记录 |
| `accept-text SCRATCH_DB ALIAS` | 在独立库启动网关，验证访问密钥、可用模型、聊天、计费和预算 |
| `rollback-text` | 放行前恢复旧表，隔离迁移副本 |
| `release-text` | 验收通过后复核基准，授予运行权限并开放写入 |
| `verify-call REQUEST_ID ALIAS` | 核对放行后的聊天调用和账单，不再次发送请求 |

**验收会向配置的上游发送真实请求，可能收费。** 验收库保留数据。放行后禁止直接回切，防止丢失新增请求与账单。测试脚本只访问本机临时 PostgreSQL 和模拟上游。

## P20 放行后增量核对与安全回切

适用于 P19 已放行且仍保留冻结原表的数据库。先用 `verify-call` 核对真实调用，再用 `./script/db.sh check-delta` 查看变动表、新增请求总数和未恢复数。

| 命令（`./script/db.sh`） | 作用 |
|---|---|
| `check-delta REPORT` | 核对两套结构、密钥、账单和预算，导出绑定本次切换的摘要 |
| `recover-delta REPORT` | 停写后补齐冻结旧表，逐表复核，重复执行不重复扣费 |
| `rollback-released REPORT` | 仅在报告仍有效且恢复完成时回切，保留并冻结新版数据 |

回切前须停止全部实例和写入任务。新增调用后需重新出报告并恢复。配置分叉或账务不平会阻止回切。操作顺序和限制见[部署文档](doc/部署.md#12-放行后增量核对与安全回切p20)。

## P21 放行后配置反向迁移

继续使用 P20 的 `check-delta`、`recover-delta`、`rollback-released`。首次使用 P21 请重新生成报告。支持新供应商、渠道、模型、别名与路由、分时价格版本、访问密钥、别名授权、限流和预算配置。恢复会同时移除已撤销的授权。

新渠道按旧库文本编号重新加密。恢复前确认 `GW_CHANNEL_KEY_VERSION` 指向旧版能读取的密钥，并在 `GW_CHANNEL_KEYS` 中保留两端需要的版本。历史价格被改写、已吊销密钥被重新启用时会阻止回切。已有渠道的编辑与轮换规则见 P22。详见[配置恢复说明](doc/部署.md#13-放行后配置反向迁移p21)。

## P22 已有渠道编辑与密钥轮换

沿用 `check-delta`、`recover-delta` 和 `rollback-released`。核对会从冻结配置开始，逐条比对渠道编辑记录、版本和两侧密文摘要。名称及计费模式变更保留原密文。地址、协议或渠道凭据变更后，只有重新验证并启用的渠道才能以启用状态回切。

遇到审计缺口、密文冲突或版本倒退时停止恢复。旧库保留历史尝试的配置版本、冻结价格及原始账单。密钥准备和异常处理见[部署文档](doc/部署.md#14-已有渠道编辑与密钥轮换p22)。

## P23 早期渠道审计兼容与人工核对

当 `check-delta` 提示 `manual channel review required`，用 `review-delta REPORT` 查看渠道、变更类型、版本、指纹及确认状态。核实外部变更凭证后，逐条执行 `confirm-delta REPORT CHANNEL FINGERPRINT TICKET`。确认只记录决定，所有冲突通过后才可用同一份报告执行 `recover-delta` 和 `rollback-released`。

支持早期地址或协议与密钥同时修改，以及缺少单次编辑记录的情形。版本倒退、已有审计链矛盾、解密失败、缺少必要探测或启用记录仍会阻止恢复。详见[人工核对流程](doc/部署.md#15-早期审计与逐渠道人工核对p23)。

## P24 多次渠道编辑与跨版本审计核对

沿用 P23 的 `review-delta` 和 `confirm-delta`。核对结果新增 `scope`，显示起止版本、缺失版本区间、留存编辑数、地址或协议变化次数和已知轮换次数。即使地址和凭据最终回到原值，多次早期变更仍需人工核对。审计继续缺失或确认范围变化后，原确认失效。

恢复仅同步最终配置，保留历史尝试和账单，不补造缺失审计。升级后未执行的 P23 确认需重新核对。详见[跨版本核对流程](doc/部署.md#16-多次渠道编辑与跨版本审计核对p24)。

## P26 管理台金额、会话和账单查询

管理台按十进制字符串显示金额，保留至多 8 位小数。退出成功或收到当前会话的 401 后清空本地会话和目录。遇到 403、服务异常或网络中断时保留登录界面中的账号状态并提示重试。前端回归命令为 `node --test web/test/*.test.js`。

- GET `/api/admin/reconciliation?page=1&page_size=10&state=pending` 分页读取核对记录，状态可选 pending、confirmed，省略时查询全部。无参数时兼容原有 200 条数组。
- GET `/api/admin/costs/details?page=1&page_size=10` 分页读取费用明细，原有 `/api/admin/costs` 汇总行为不变。
- 两个分页接口均可用 `request_id` 精确筛选，页码从 1 开始，每页默认 10 条，最多 100 条。返回 `{total, items}`，总数按当前租户和筛选条件计算。
- GET `/api/admin/channel-models` 一次查询全部渠道模型，按渠道 ID 和上游模型名排序。单渠道接口继续可用。

## P27 管理台构建与自动化测试

安装前端依赖后运行 `npm --prefix web run check`。该命令依次执行 Node 测试、Vite 生产构建和无头 Chrome 测试。生产构建遇到 Svelte 编译警告即失败，开发模式仍展示警告。可用 `npm --prefix web test` 单独检查金额、会话和构建警告处理。

浏览器测试需要本机已安装 Chrome，macOS 默认读取应用目录，Linux 默认调用 `google-chrome`。可用 `CHROME_BIN` 指定 Chrome 或 Chromium 的可执行文件。测试用临时用户目录和随机回环端口加载 `web/dist`，模拟管理接口，覆盖登录退出、8 位小数、205 条核对记录分页与筛选、30 个渠道的模型批量加载及趋势图键盘操作。单独运行 `npm --prefix web run test:browser` 前先构建前端。CI 在构建后对同一份产物运行浏览器测试。

## P28 管理台真实联调

在仓库根目录执行 `HEX_OFFLINE=1 ./script/test-pg.sh --browser`。需要已安装的前端依赖、Erlang 构建依赖、PostgreSQL 服务端工具、Node.js 和本机 Chrome。可通过 `PG_BIN` 和 `CHROME_BIN` 指定工具位置。该模式先构建管理台，再创建独立的临时 PostgreSQL 库，应用迁移和运行账号授权，加载 eadm 测试用户与角色。常规 `./script/test-pg.sh` 仍独立执行历史迁移、压力和恢复回归。CI 分别运行两条命令。

浏览器直接加载本机 Cowboy 提供的生产包，通过真实管理接口完成以下验证。

1. 错误密码被拒绝，正确密码登录获得管理员会话，无 CSRF 的退出请求被拒绝。
2. 新建供应商、渠道，探测本机模拟上游、启用渠道并添加模型。创建别名、保存线路草稿并发布。
3. 搜索 eadm 用户，授权并签发访问密钥，检查模型列表和密钥轮换。原始上游模型名返回 403，已授权别名可以完成 Chat Completions 调用。
4. 对没有价格策略的采购记录按请求 ID 核对，确认费用明细保留 8 位小数。撤销密钥、退出，再检查数据库中的核对金额、撤销状态和会话清理结果。

网关与模拟上游使用随机回环端口，PostgreSQL 只监听私有 Unix 套接字。Chrome 使用临时用户目录，通过本机匿名管道接受测试指令，测试结束清理临时目录。账号和角色使用 `test/eadm_fixture.sql` 中的测试数据，无需外部账号、数据库或模型服务。

## P29 分时计价、预算与限流联调

沿用 `HEX_OFFLINE=1 ./script/test-pg.sh --browser`。在 P28 账单核对后，Chrome 通过管理台发布按上海时间分段的 CNY 策略，分别绑定渠道模型采购价和别名参考价，配置同一访问密钥的限流与月度预算。测试不调整系统时钟。

- 每百万 Token 输入价 10、输出价 30，缓存读取价在正午从 2.00005 切换为 4.00005。模拟上游返回 1200 输入（含 200 缓存读取）和 300 输出。浏览器按请求开始时间核对费用分项、账单接口与页面。Common Test 另取已发布策略在 11:59:59、12:00 和次日 00:00 的费率，调用实际计价模块验证金额依次为 `0.01940001`、`0.01980001`、`0.01940001`。
- 硬预算为 `0.02100000`。模拟上游暂停响应，浏览器检查余额、并发限制和在途额度耗尽，Common Test 核实数据库预留后放行。结算后预留归零，剩余额度不足时再次拒绝。改为软预算后允许超限，页面显示已达上限。
- 分别断言 HTTP 429 对应的 `rpm`、`tpm`、`concurrency` 和 `budget_exhausted`。被拒绝的请求不得到达模拟上游。数据库预算桶累计支出必须等于两次已预留调用的采购金额之和，参考价单独展示。

## P30 运营概览、调用日志与费用联调

运行 `HEX_OFFLINE=1 ./script/test-pg.sh --browser`。管理台用同一别名发布主备两条线路，优先级分别为 0、1，两个渠道模型都绑定 P29 的采购策略。联调继续使用临时数据库、真实管理接口及本机模拟上游。

- 模拟首帧后带用量断流，验证只发生一次尝试。另一次请求让主渠道返回带用量的 429，由备用渠道完成 SSE。整个用例共 5 次请求、6 次尝试、4 次成功、4519 个 Token。
- 运营概览按请求统计首字 P95 和有效样本数。浏览器从两次流式请求的实际首字延迟独立计算连续百分位，核对概览、趋势图和日志。无首字样本时显示 `—`。调用日志支持按状态和请求 ID 筛选，费用统计按渠道和别名分别核对。
- 断流和 429 的待核对金额分别为 `0.00014000`、`0.00005000` CNY。通过管理台将两笔金额核对为 `0.00017001`、`0.00002002`，验证原始账单仍可查看、待核对归零、预算已用金额按差额调整。预算仅汇总有预留记录的采购成本，参考价不计入支出。

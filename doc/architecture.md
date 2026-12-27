# GateWong 自用 AI 网关设计

设计稿，运行边界为一个 Erlang/OTP release、一个 PostgreSQL 数据库。Svelte 打包进 release。只依赖已有 eadm 用户与角色数据。管理工具 MCP 单独按需启动，不参与网关运行。

## 1. 代码取舍

| 本机仓库及文件 | 采用的行为 | 本项目的调整 |
|---|---|---|
| ai-gateway-api/app/services/channels_service.py、models_service.py | 探测后启用、已启用渠道保留历史、别名发布修订 | 密钥轮换后重新验证，按实际线路记采购成本 |
| ai-gateway-api/app/gateway/selector.py、pipeline.py、domain/pricing.py | 优先级、加权无放回、发生时价格、分时计价 | 单节点 ETS 限流，PG 持久预算，区分请求和尝试 |
| ai-gateway-ui/src/styles/theme.css、views/{channels,models,pricing} | 浅色蓝白主题、工具栏、详情抽屉、价格时段表 | Svelte 5 重新实现，舍弃 Vue、Element Plus 和企业身份流程 |
| buddywong/src/gateway.py | 模型别名、账号切换、SSE 用量、首字耗时 | 增量解析事件，保留每次尝试，避免缺失用量误记为零 |
| mergewong/web/src | App、Sidebar、Topbar、pages、api.js 分层 | 以 ai-gateway-ui 为视觉基准 |
| eadm/rebar.config、.github/workflows/dockerpush.yml | rebar3、relx、Gun、epgsql、连接池、标签发布 | Cowboy 直接处理流和静态资源，无模板渲染；依赖固定版本并提交锁文件 |

原有《后端可复用组件清单》仅用于核对异常场景。无需企业 SDK、系统登记、员工同步、客户中心或自定义来源头。调用方只配置兼容端点、Key 和模型别名。

## 2. 身份与数据边界

目标库名 eadm 来自 eadm/config/db.config，实际库和 schema 待在线核实。遵循 script/postgres/datastruct.sql、src/eadm_utils.erl、src/controllers/eadm_login_controller.erl。禁止在已有库重放初始化脚本。新表集中到 gatewong schema，迁移账号独立，运行账号仅有业务表读写及指定身份字段读取权限。

- 后台登录使用 eadm_user.id、tenantid、loginname、username、passwd、userstatus、deleted。按配置租户和登录名参数化查询，必须唯一、userstatus=0 且 deleted=false。复用 eadm 的 verify_password 兼容逻辑和部署时的 nova.secret_key，独立注入，不复制配置文件。缺失密钥时关闭本地登录。校验成功创建独立、可撤销的 HttpOnly、Secure、SameSite 会话，写操作检查 CSRF。改密、开户留在 eadm。
- eadm_userrole.userid → eadm_user.id，roleid → eadm_role.id。过滤软删除和 rolestatus 非零。vi_userpermission.id 是关联行 ID，视图未检查 userstatus，不能作为用户 ID 或单独鉴权依据。多角色按允许项合并。已有 rolepermission 的 dashboard、usermanage 等不自动授予网关管理权。首版用配置中的 eadm 角色 ID 白名单映射管理员和只读权限，默认拒绝，权限变更后下次管理请求重查。
- 模型访问用独立的 gw_ 随机 Key，后台只显示一次。api_keys 保存前缀、摘要、owner_id char(12)、租户、项目标签、过期及撤销时间。key_aliases 白名单限制模型。请求不接受自报用户覆盖归属。每次准入联查所有者有效状态，撤销后阻止新请求。无第二套用户、角色、密码表。
- 渠道密钥仅存密文、随机 nonce 和密钥版本，主密钥与 eadm 密钥隔离。只允许管理员配置可信上游地址，关闭自动重定向，校验 TLS，内网模型单独列入允许范围。默认不记录正文、附件、Authorization、Cookie 或上游原始错误体。

## 3. OTP 与请求路径

按 eadm 单应用组织，根目录保留 rebar.config、rebar.lock、config、src、priv、test、script、web、Dockerfile、docker-compose.yml。src 子目录在 rebar.config 明确声明。模块统一 gw_ 前缀。

| 模块组 | 进程与职责 |
|---|---|
| gatewong_sup | one_for_one，依次启动 PG 池、配置、流控、上游连接、后台任务、HTTP；就绪检查要求数据库和首份快照可用 |
| src/http | Cowboy 每请求独立执行 gw_pipeline，管理 API 与模型 API 分开认证。/admin 静态页独立于 /v1 |
| src/config | gw_snapshot 在一致性事务读取发布版本，构建不可变配置，ETS 单条原子替换。请求只取相关候选与价格。NOTIFY 唤醒，周期比对版本补漏 |
| src/routing | gw_selector 纯函数，gw_limiter 分片管理 RPM、TPM 与并发租约，监控请求进程退出释放。gw_breaker 按渠道和渠道模型分别统计 |
| src/providers | gw_provider behaviour 定义 encode_request、parse_response、decode_event、classify_error。Gun 按上游和凭据版本复用连接，限制并行流与等待队列 |
| src/billing | gw_usage 归一化，gw_price 纯函数，gw_ledger 负责短事务与幂等 |
| src/jobs | 定时探测、日报、异常账单核对。jobs 表按 run_at 索引，FOR UPDATE SKIP LOCKED 短事务领取，租约到期重领，退避重试和失败列表 |

避免将整条请求交给单个 gen_server。PG 连接只在短事务占用，流式生成时释放。单机重启后短期限流窗口重置，持久预算不重置。扩大至多实例前先解决全局限流，可按主体固定分片或使用共享计数器。

### 调用实例

调用方通过 GET /v1/models 仅看到获授权的已发布别名。POST /v1/chat/completions 传 model=code-fast、messages 和可选 stream。第一期支持兼容 Chat Completions 的云端和本地端点，后续单独增加 Responses、Anthropic Messages 和 Gemini 适配。未支持的工具、视觉、结构化输出明确拒绝，避免静默丢参数。

1. 限制请求大小，校验 Key 和用户。准入时插入请求行，由数据库生成自增 request_id 并回填 `x-request-id`。冻结请求开始时间、别名修订、价格版本及候选列表。按能力、上下文长度、停用、熔断和并发过滤。
2. 优先级小的先选，同级按正整数权重无放回抽取。例如 A/B 同级 7/3，C 次级，正常首选约 70%/30%，C 只兜底。管理页提供模拟选路，显示排除原因且不发真实请求。
3. 准入时扣一次请求配额。预算启用时，PG 原子条件更新 reserved，要求 spent + reserved + 本次预留不超过上限。按输入上界与输出限制估算，缺乏可靠上界时仅支持软预算。每次新增上游尝试单独预留，失败确认无成本才释放。数据库不可用时拒绝新增计费请求。
4. 发出前创建 attempt，替换目标模型和鉴权头。默认最多两次尝试，共享总截止时间。连接未建立、明确拒绝的 429 可换线，尊重 Retry-After；参数错误不重试，凭据错误隔离并告警。已发出但结果未知默认不重放。熔断示例为 60 秒内至少 10 次且失败率达 50%，冷却 30 秒后单探针半开。
5. SSE 在提交下游响应头前完成上游状态检查。按完整事件解析，处理跨块 UTF-8、CRLF、多行 data、空 choices 的 usage 尾帧。限制缓冲并按下游速度读取。提交后禁止换线。客户端关闭则取消对应 Gun 流。记录首个内容事件耗时、总耗时、终止原因。发送结束帧前持久化已知用量。中断、进程退出和超时均走同一收尾逻辑，进程崩溃由任务扫描未结尝试。

## 4. 数据模型与计价

| 表 | 约束与用途 |
|---|---|
| providers、channels、channel_models | 供应商下多渠道，渠道含协议、地址、凭据版本、billing_mode、探测版本和状态。渠道内 upstream_model 唯一，模型记录能力和采购价策略 |
| aliases、routes、alias_revisions | 别名唯一，草稿线路唯一键为别名与渠道模型。发布时校验可用线路、记录 JSONB 快照并切换当前修订。回滚生成新修订，不能复活已禁用渠道 |
| price_policies、price_versions、price_periods | 同策略版本唯一，已生效版本不可修改。按 effective_at 取请求开始时已生效的最新版本。价格、币种、时区随版本冻结 |
| requests、attempts | 请求含 owner_id、key_id、alias_revision_id、状态。主键 `bigint` 自增，带 `inserttime`。尝试唯一键 (request_id, seq)，含渠道模型、上游请求号、时延、原始 usage 白名单、来源及价格版本 |
| cost_entries、budget_buckets、reservations | 按 attempt_id 和费用类型唯一入账，冲正另记关联记录。预算按主体、币种、账期唯一。预留按尝试唯一 |
| admin_audit、jobs | 管理变更脱敏记录操作者、对象、前后差异。异步任务按业务去重键唯一 |

按 key_id 和 started_at、channel_model_id 和 started_at 建查询索引，未结尝试单独建部分索引。时间存 timestamptz。报表按币种分组，不直接合计人民币和美元。

表分三类：业务表（providers、channels、aliases、api_keys、价格策略）用 `char(12)` 序列主键，前缀大写，带 `created_at`/`updated_at`/`deleted_at`/`created_user`/`updated_user`/`deleted_user`/`deleted` 七个运维字段；流水表（requests、attempts、cost_entries、jobs、daily_reports）用 `bigint` 自增主键加 `inserttime`，只追加不软删；关联表用复合自然键。约束与索引一律显式命名（`pk_`/`uni_`/`fk_`/`non_`），每张表和每个列都有中文备注。

**两种金额分开看。** 参考项目别名绑定策略，得到统一口径的参考费用，每个逻辑请求最多计一次。自用新增渠道模型采购价，所有实际产生费用的尝试分别记成本。看板默认展示采购成本，不叠加参考费用。渠道 billing_mode 用于识别采购合同，包月另列固定支出和等效单价，不重复算作按量支出。

**计量顺序。** 优先上游 usage，区分累计值覆盖与增量相加。缺失时按已验证模型对应分词器估算，记录编码版本和 ESTIMATED；无法估算标 MISSING，数量为空。不能把字符数除四当成中文账单。工具参数、系统消息、模板和多模态都可能引入偏差。缓存读写和推理量按供应商定义拆分，已包含在总量的子项不得重复收费。

**分时规则。** 默认 Asia/Shanghai，WORKDAY 或 WEEKEND 优先，ALL 兜底。每组区间左闭右开，无空档覆盖 0 到 1440，跨午夜拆行。要求 ALL 或工作日与周末两组齐全。发布时检查负价、重叠、缺口。调用跨时段或改价仍用开始时的版本。

**金额精度。** 单价为每百万 Token 的货币金额，接口传十进制字符串。Erlang 用整数定点数，每项按半偶舍入到 8 位小数再求和，PG 存 numeric(28,8)。示例输入 1200 含缓存读取 200，普通输入、缓存、输出单价为 10、2、30，输出 300。成本为 (1000×10 + 200×2 + 300×30) / 1000000 = 0.01940000 元。未配置缓存折扣时用输入总量计一次。

**结算与修复。** 成功且上游有完整用量标 PRICED，估算或中断有用量标 PENDING_REVIEW，缺价标 NO_POLICY，无用量标 NO_USAGE。未知费用不展示为免费。事务锁定尝试，写费用、释放预留、更新预算及终态一并提交。重复收尾不能二次累计。故障遗留记录保持待核对，按上游请求号或渠道账期核对后冲正，不自动重发模型调用。数据库和上游之间无法保证跨系统恰好一次。

## 5. Svelte 管理台

采用 Svelte 5、Vite、Lucide，web/src/{components,pages,api}。主题按原 UI 的 #f5f7fb 背景、白色卡片、#1e293b 字体、#3b82f6 强调色。左侧导航、顶部状态、表格工具栏、弹窗编辑、右侧抽屉看详情。列表筛选和分页保存到 URL。前端隐藏按钮之外，后端逐项验权。

| 页面 | 核心交互与 /api/admin 下的接口 |
|---|---|
| 概览 | GET /overview，按日查看请求数、首字 P95、成功率、Token、已确认成本、待核对金额 |
| 渠道 | /providers、/channels、/channels/{id}/models；新建待验证，test 成功后 activate，修改凭据或地址使测试失效。disable 前列引用。仅未曾激活且无引用的待验渠道可删除 |
| 模型与路由 | /aliases/{id}/routes、simulate、publish、revisions，比较草稿与线上版本，显示权重和能力冲突 |
| 价格 | /price-policies/{id}/versions，分时表、时间轴、试算、预约生效、版本差异 |
| 访问密钥 | /keys，选择现有 eadm 用户、项目标签、授权别名、有效期，轮换和撤销。用户搜索只返回必要字段 |
| 调用与对账 | /requests/{id} 展开各次尝试、切换原因、用量来源和费用计算过程。/costs 按渠道、用户、Key、别名和日期聚合，导出脱敏数据 |

## 6. OCaml 对账工具

在线计费只维护 Erlang 一份公式，OCaml 只做离线核对。`tools/reconcile` 以 dune 构建独立 CLI，读取脱敏的渠道账单 CSV 和网关成本 JSONL，按渠道、币种、上游请求号匹配，输出漏单、重复、金额差异、无法匹配项和账期汇总。金额按 10^8 定点整数处理，输入不含密钥、提示词或口令，不连接生产库，运行镜像不安装 OCaml。CI 用 `dune runtest` 独立验证，不依赖 Erlang 工具链。

分词精度暂未接入：上游缺 usage 时仍标 MISSING。若将来大量上游缺 usage 且确有收益，再比较真实样本并接入受监督的常驻 Port 池，以长度前缀传递版本化消息，限制队列、超时和重启频率。避免为每个请求拉起进程，也不在两个语言中分别维护一套在线费率规则。

## 7. CI 与交付顺序

- PR 的 ci.yml 使用 setup-beam、固定 OTP 和 rebar3、npm ci、前端构建、EUnit、Common Test、临时 PG 和模拟上游。用最小身份表夹具确认停用、软删除、多角色、租户隔离。禁止访问真实数据库。OCaml 工具在独立 job 里运行 `dune runtest`，不依赖 Erlang 工具链。
- 标签 v* 触发 release.yml，先过上述测试，再将 web/dist 复制到 priv/static，执行 rebar3 as prod release。按目标平台分别构建 Linux amd64、arm64 镜像，验证启动、迁移、就绪和 SSE，再发布版本及提交号。不同架构不得共享已编译的 release。参考 eadm，暂不构建 s390x。
- 第一阶段打通 eadm 登录、渠道探测、别名发布、Key、单条流式调用和成本明细。验收用模拟上游拆分尾帧，确认一次请求只记一次费用。
- 第二阶段加入加权切换、熔断、预算、版本回滚。测试 A 返回 429 后 B 成功、首帧后断流不换线、并发抢最后额度、跨午夜改价、重复结算和 PG 短暂中断。
- 第三阶段增加 OCaml 对账、供应商原生协议及更多计价维度。按实际账单差异决定优先级。

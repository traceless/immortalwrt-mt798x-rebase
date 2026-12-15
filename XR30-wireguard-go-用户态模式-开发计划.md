# XR30 WireGuard 用户态模式开发计划

- 状态：待实施（已评审通过方案）
- 日期：2026-12-15
- 关联组件：`package/luci-app-wgmanager`、`package/network/utils/wireguard-tools`、新增 `package/wireguard-go`
- 目标设备：CMCC XR30（mediatek/filogic，aarch64_cortex-a53，musl，内核 6.12）

## 1. 背景

当前 XR30 固件采用内核 WireGuard（`CONFIG_PACKAGE_kmod-wireguard=y` + `wireguard-tools` + `luci-proto-wireguard` + 自研 `luci-app-wgmanager`）。

netifd 的协议脚本 `package/network/utils/wireguard-tools/files/wireguard.sh` 第 60 行硬编码 `ip link add dev <if> type wireguard`，完全依赖内核模块。一旦内核模块缺失或被裁剪，整个 WireGuard 功能不可用，且没有任何降级路径。

引入 `wireguard-go`（WireGuard 官方 Go 用户态实现）作为可选后端，在实例级别手动切换，用于内核模块不可用的兜底场景。

## 2. 目标与非目标

### 目标

1. 实例级新增"实现方式"选项：`kernel`（默认）/ `userspace`。
2. 用户态模式下由 `wireguard-go` 创建 TUN 设备承载数据面，配置、路由、防火墙、nft、客户端管理与内核模式完全共用。
3. 配置缺失依赖（二进制或 `/dev/net/tun`）时，保存阶段直接拒绝并给出明确提示，不允许保存后才失败。
4. 自检覆盖后端依赖，总览页显示当前实际生效的实现方式。

### 非目标（本期不做）

1. **不做 auto 自动回退**：不根据内核模块可用性静默切换，避免用户不知情地跑在低性能路径上。
2. **不新增协议名**：不引入 `proto=wireguard_go`，继续复用 `proto=wireguard`。
3. 不改动 peer/客户端/备份/到期等既有业务逻辑。
4. 不替换内核模块，两种实现共存于镜像内。

## 3. 已确认的关键决策

| 决策 | 结论 | 理由 |
|---|---|---|
| 二进制引入方式 | 预编译入库，构建期不需要 Go 工具链 | 与 iStoreOS quickstart 后端做法一致，构建快、可复现、离线可装 |
| 默认策略 | 手动切换，默认 kernel | 行为可预期；用户态性能差异需真机实测后再谈默认值 |
| 协议名 | 复用 `proto=wireguard` + `option userspace` | wgmanager 内 3 处 `proto == 'wireguard'` 判断与 luci-proto-wireguard 原生页面零改动 |
| 进程托管 | netifd `proto_run_command` | ifdown/删除实例时进程自动回收，无需自写 init 脚本与 kill 逻辑 |
| 分发形态 | 标准 apk，固件内置一份，另留存离线 apk | 兼顾刷机即用与不刷机补装 |

## 4. 方案设计

### 4.1 配置模型

`/etc/config/network` 中 WireGuard 接口段新增一个可选字段：

```
config interface 'wg0'
    option proto 'wireguard'
    option private_key '...'
    option listen_port '51820'
    option userspace '1'        # 新增：缺省或 '0' 表示内核实现
```

语义：

- 字段缺失 / `0` → 内核实现（当前行为，完全不变）。
- `1` → 用户态实现。
- 该字段不写入 `/etc/config/wgmanager`，只作为 network 接口段属性存在，保证与 LuCI 原生 WireGuard 页面共存时不产生第二份状态。

### 4.2 数据路径对比

```
内核模式：  报文 → wg0(内核 wireguard dev) → 内核 crypto → 物理网卡
用户态模式：报文 → wg0(TUN) → wireguard-go 进程 → Go crypto → 物理网卡 socket
```

两者对上层完全等价：接口名同为 `wg0`，fw4 zone、nft 链、静态路由、`wg show` 输出都一致。

### 4.3 proto 脚本流程（`wireguard.sh`）

```
proto_wireguard_setup(config):
  ensure_key_is_generated
  读取 userspace / mtu / ... 配置

  if userspace = 1:
      # 用户态分支
      proto_run_command "$config" /usr/bin/wireguard-go -f "$config"
      轮询等待 /var/run/wireguard/$config.sock 出现（上限约 5s）
      等待失败 → proto_setup_failed 并退出
      ip link set mtu ${mtu:-1420} dev "$config"     # 关键：TUN 默认 1500
  else:
      # 内核分支（保持现状）
      ip link add dev "$config" type wireguard（不存在时）

  proto_init_update "$config" 1
  printf "<生成好的 wg 配置>" | wg syncconf "$config" /dev/stdin
  地址/路由/endpoint 依赖处理（与现状一致）
  proto_send_update "$config"

proto_wireguard_teardown(config):
  ip link del dev "$config"        # 兜底；进程由 netifd 结束
```

要点：

1. `modprobe -q wireguard` + 检查 `/sys/module/wireguard` 仅用于**内核模式下的友好报错**（模块是自动加载的，不能只靠目录判断可用性）。
2. 用户态必须在 `wg syncconf` 之前确认 socket 就绪，否则会拿到 "Unable to access interface" 类错误。
3. `proto_run_command` 让 wireguard-go 成为该接口的 proto task，进程异常退出时 netifd 会感知，这是进程自愈的基础（自愈行为需在验证阶段实测确认）。
4. TUN 设备 MTU 默认 1500，与内核 WireGuard 的 1420 不同，必须显式设置，否则出现分片与性能异常。

### 4.4 状态与自检

后端新增模式识别：解析 `ip -d link show <if>`，出现 `wireguard` 为内核模式，出现 `tun` 为用户态模式。

自检新增项：

| code | 级别 | 条件 |
|---|---|---|
| `backend_bin_missing` | error | 配置为用户态但 `/usr/bin/wireguard-go` 不存在或不可执行 |
| `backend_tun_missing` | error | 配置为用户态但 `/dev/net/tun` 不存在 |
| `backend_kmod_missing` | error | 配置为内核但 `modprobe wireguard` 失败 |
| `backend_socket_missing` | error | 配置为用户态、接口已启用，但 `/var/run/wireguard/<if>.sock` 不存在 |
| `backend_mode_mismatch` | warn | uci 声明与 `ip -d link show` 实际类型不一致（提示需重新拉起接口） |

### 4.5 界面

- 实例配置表单新增"实现方式"下拉：`内核（默认）` / `用户态`。
- 保存前若选用户态且依赖缺失，后端返回错误，前端提示具体缺失项。
- 总览页在实例名旁显示模式徽标（`kernel` / `userspace`），自检面板展示对应条目。

## 5. 改动清单

| # | 文件 | 位置 | 改动内容 | 估算 |
|---|---|---|---|---|
| 1 | `package/network/utils/wireguard-tools/files/wireguard.sh` | `proto_wireguard_init_config`（L18-30）、`proto_wireguard_setup`（L43-155）、`proto_wireguard_teardown`（L162-165） | 新增 `userspace` 选项、探测内核可用性、用户态分支、socket 等待、MTU 默认值、teardown 兜底 | +45~55 行 |
| 2 | `package/wireguard-go/`（新增） | — | `Makefile`（仅安装二进制 + apk 元数据）、`files/wireguard-go` | +25 行 + 2.8MB 产物 |
| 3 | `package/luci-app-wgmanager/root/usr/share/wgmanager/wgmanager.uc` | `rpc_save_server`（L588-683） | 解析并校验 `userspace`、写入 network 段、检测模式变化后先 `ifdown` 再 `ifup` | +12 行 |
| 4 | 同上 | `rpc_create_instance`（L1298-1336） | 新实例写入默认 `userspace=''`（显式置空，避免继承） | +4 行 |
| 5 | 同上 | `rpc_import_backup`（L1108-1180） | 备份恢复时解析并保留 `userspace` | +5 行 |
| 6 | 同上 | `rpc_get_config`（L501-530）、`rpc_list_instances`（L1278-1297） | 返回值增加 `userspace` 与实时 `mode` 字段 | +8 行 |
| 7 | 同上 | 新增 `iface_mode(name)` | 基于 `ip -d link show` 判别实现方式 | +12 行 |
| 8 | 同上 | 自检区（L1411 起） | 新增 `check_backend()` 五项检查并挂入自检汇总 | +20 行 |
| 9 | `package/luci-app-wgmanager/htdocs/luci-static/resources/view/wgmanager/overview.js` | 表单构建（L148-173）、`save()` payload（L222-235）、`cfg` 默认值（L506-513）、总览渲染 | 下拉控件、字段收集与回填、模式徽标 | +25~35 行 |
| 10 | `.config` | — | `CONFIG_PACKAGE_luci-app-wgmanager` 依赖链上新增 `CONFIG_PACKAGE_wireguard-go=y` | 1 行 |

合计约 130~160 行增量代码，不重构既有逻辑。

### 打包约束

- apk 版本号不能含连字符，使用 `0.0.20261025` 形式（不加 `-r1`，或用 `_r1`）。
- Go 静态二进制在打包阶段二次 strip 可能出错，Makefile 中设置 `STRIP:=:`，二进制本身编译时已带 `-ldflags="-s -w"`。
- `DEPENDS:=+kmod-tun`（当前 `CONFIG_PACKAGE_kmod-tun=y` 已满足）。

## 6. 二进制资产记录

| 项 | 值 |
|---|---|
| 上游仓库 | https://github.com/WireGuard/wireguard-go |
| commit | `b3bc704ef0ee21a36298601a9e1e5ff90377ac52`（2026-10-25） |
| 构建工具链 | go1.23.1 linux/amd64（`GOTOOLCHAIN=auto` 自动获取） |
| 目标平台 | `GOOS=linux GOARCH=arm64 CGO_ENABLED=0` |
| 编译参数 | `-trimpath -ldflags="-s -w"` |
| 产物大小 | 2.8 MB（gzip 后 1.2 MB） |
| sha256 | `0136fe4c27c91095ed8bd0ce46a248b569c1dd5e78ce4e77d579d596d74e71b0` |

复现命令：

```bash
git clone https://github.com/WireGuard/wireguard-go /tmp/wg-go
cd /tmp/wg-go && GOOS=linux GOARCH=arm64 CGO_ENABLED=0 GOTOOLCHAIN=auto \
  go build -trimpath -ldflags="-s -w" -o wireguard-go-arm64 .
```

## 7. 实施步骤

### 阶段 A：包与二进制

1. 新增 `package/wireguard-go/Makefile` 与 `files/wireguard-go`（上述产物）。
2. `.config` 打开 `CONFIG_PACKAGE_wireguard-go=y`。
3. 完成判据：`make package/wireguard-go/compile` 通过，产出 apk，且 `apk info -L` 只含 `/usr/bin/wireguard-go`。

### 阶段 B：proto 脚本

1. 修改 `wireguard.sh`，加入 `userspace` 解析与用户态分支。
2. 完成判据：板端手工执行 `uci set network.wg0.userspace=1 && ifup wg0`，`ip -d link show wg0` 显示 `tun`，`wg show wg0` 正常，客户端可握手。

### 阶段 C：wgmanager 后端

1. 三处写入点透传 `userspace`；新增 `iface_mode()`；`rpc_get_config`/`rpc_list_instances` 输出模式。
2. 保存时检测模式变化，执行 `ifdown` → 等待设备消失 → `ifup`。
3. 新增 `check_backend()` 并接入自检。
4. 完成判据：`ubus call luci.wgmanager get_config` 返回 `userspace` 与 `mode`，自检能正确报出缺失依赖。

### 阶段 D：前端

1. 表单加下拉、收集与回填、总览徽标、错误提示。
2. 完成判据：页面切换模式保存后，徽标与实际 `ip -d link show` 一致；缺依赖时保存被拦截并提示。

### 阶段 E：验证与固化

1. 按第 8 节用例逐项验证。
2. 结论（吞吐/CPU 数据、已知坑）回写至 `package/luci-app-wgmanager/README.md`。
3. 完成判据：全部用例通过，文档更新完成。

## 8. 验证用例

| # | 场景 | 步骤 | 预期 |
|---|---|---|---|
| 1 | 用户态基本连通 | 实例设 `userspace=1`，保存 | 接口为 tun，客户端握手成功，可访问 LAN 与公网 |
| 2 | 内核模式回归 | `userspace=0` | 与改动前行为完全一致，`ip -d link show` 显示 `wireguard` |
| 3 | 模式往返切换 | kernel → userspace → kernel，各 3 次 | 每次切换后无残留设备/socket，配置与 peer 不变，无 `syncconf` 报错 |
| 4 | 内核模块缺失 | 编一版不含 `kmod-wireguard` 的固件，实例设 `userspace=1` | 正常可用；`userspace=0` 时自检报 `backend_kmod_missing` 且保存被拒 |
| 5 | 进程崩溃自愈 | `kill -9 $(pgrep wireguard-go)` | netifd 感知并重新拉起，socket 与设备恢复，`wg show` 有握手 |
| 6 | 多实例 | 新建 wg1 设为用户态，wg0 保持内核 | 两个实例同时可用，nft/防火墙互不干扰，删除实例无残留 |
| 7 | 备份往返 | 导出备份（含用户态实例）→ 清空 → 导入 | `userspace` 字段保留，导入后仍为用户态 |
| 8 | 重启自启 | `reboot` | 实例自动拉起，模式与重启前一致 |
| 9 | 吞吐对比 | 同一链路 iperf3，分别用两种模式 | 记录吞吐与 CPU 占用，作为后续是否调整默认值的依据 |
| 10 | 依赖缺失拦截 | 删除二进制后尝试保存用户态 | 保存被拒，提示 `backend_bin_missing` |

## 9. 风险与回滚

| 风险 | 影响 | 缓解 |
|---|---|---|
| 用户态吞吐低于内核 | 高带宽场景性能下降 | 默认 kernel；文档标注实测数据；用户显式选择才生效 |
| Go runtime 常驻内存 | 约 10MB 级额外占用 | 仅在用户态模式下产生 |
| 进程与设备回收顺序 | 切换模式时可能出现同名设备冲突 | 保存路径强制 `ifdown` → 等待设备消失 → `ifup` |
| netifd 对进程退出的处理不确定 | 自愈行为可能与预期不符 | 验证用例 5 实测；若不满足，改用 procd 托管 |
| 打包 strip 破坏 Go 二进制 | 包安装后无法执行 | Makefile 关闭二次 strip；安装后自检校验可执行 |
| 与内核模块共存导致镜像变大 | +1.2MB（压缩后） | 可接受，镜像当前 61MB |

回滚方案：

1. 单实例回滚：`uci set network.wg0.userspace=0 && ifup wg0`。
2. 整体回滚：从 `.config` 移除 `CONFIG_PACKAGE_wireguard-go` 重新编译；`userspace` 字段对旧脚本是未知字段，会被忽略，不影响启动。

## 10. 待确认事项

1. 用户态模式下 `mtu` 未配置时的默认值确认为 1420（与内核一致），而非 TUN 默认 1500。
2. 是否需要把 `wireguard-go` 加入默认固件（当前计划：加入），以及是否保留离线 apk 供在网设备补装。
3. 自检 `backend_mode_mismatch` 仅在页面提示，不自动修复。

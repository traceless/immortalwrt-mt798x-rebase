#!/bin/sh
# fw4 reload 后立即纠正 HNAT 的 WAN 绑定：
# hnat-detect 会按物理 WAN（eth1）重写 hnat_wan_if，蜂窝/USB 上行需要覆盖回真实出口
[ -x /usr/libexec/turboacc-hnat-wan ] && /usr/libexec/turboacc-hnat-wan

exit 0

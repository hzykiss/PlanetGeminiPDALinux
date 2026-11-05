# tools/gnss-minihost — GNSS 最小主机骨架

协议层已经**用原厂数据验证到字节级**（`minihost.py selftest` 通过）：

```
帧 = AA F0 + stuff(长度头 + ident + 载荷 + 校验) + AA 0F
长度头 = (len(载荷)+4 | seq<<12) 小端；ident 小端 16 位
校验   = (sum(长度头) + sum(载荷)) & 0xffff 小端
stuff  = 0xde -> de e0, 0xaa -> de df
```

校验基准是原厂 `/vendor/bin/mnld` 偏移 `0x365f8` 的真实帧（ident 0xFE08、
106 字节载荷、含一个被转义的 0xaa、校验 0x167a、整帧 117 字节）。
注意那帧是 **MPE 握手帧**，不是 DSP boot 帧——留着只做回归。

## 为什么只写骨架

DSP boot 帧的 ident 与载荷常量还在逆向（`docs/PROGRESS-CN.md` 续十三）。
本骨架把「拼帧 / 转义 / 校验 / 等 ACK / 往 /dev/gnss0 写」全部做好，
常量一填就能跑，不用再改协议代码。

## 用法

```bash
./minihost.py selftest          # 只跑协议自检
./minihost.py frames cfg.txt    # 打印要发的帧（hex）
./minihost.py run cfg.txt --yes # 真发（cfg 每行：ident_hex payload_hex [seq]）
```

设备侧前提：`/dev/gnss0` 存在、`gemini-config` 里 `gnss` 开关已开（或直接
`systemctl start gemini-gnss`）。**不要用 `timeout` 包住读**：被信号打断的
WMT 事务会把 CONSYS 打成 OWNER_ERROR，之后 `open()` 直接 EIO 直到重启。

# blackwell-config

`blackwell-config.sh` applies the stability settings used on a six-GPU NVIDIA RTX PRO 6000 Blackwell workstation that was dropping cards off the PCIe bus (Xid 79, "GPU has fallen off the bus"). The machine is an ASUS Pro WS WRX90E-SAGE SE with BIOS 1317, running Ubuntu with the NVIDIA open kernel driver.

The script is safe to run more than once. Files that are already correct are left alone.

## Usage

```bash
git clone git@github.com:cmc/blackwell-config.git
cd blackwell-config
sudo ./blackwell-config.sh status    # look first, changes nothing
sudo ./blackwell-config.sh all       # apply everything
sudo reboot                          # the kernel parameters need one reboot
sudo ./blackwell-config.sh runtime   # reapply the runtime settings after any reboot
```

| Command | What it does | Survives a reboot |
|---|---|---|
| `install` | Kernel parameters, NVIDIA driver option, persistence mode | Yes |
| `runtime` | GPU power limit, GPU clock lock, CPU idle states, PCIe link speed cap | No |
| `all` | `install`, then `runtime` | See above |
| `status` | Prints the state of every setting and any GPU or PCIe errors since boot | Changes nothing |

The script needs an NVIDIA driver that is already installed, with `nvidia-smi` on the path.

## What `install` changes

- **Kernel parameters `pcie_aspm=off pcie_port_pm=off`.** These are appended to `GRUB_CMDLINE_LINUX_DEFAULT` in `/etc/default/grub`, and `update-grub` is run. The first stops the kernel from enabling PCIe link power saving. The second stops it from powering down the PCIe root ports. The original file is kept as `/etc/default/grub.blackwell-config.bak`.
- **Driver option `NVreg_DynamicPowerManagement=0x00`.** This stops the driver from powering GPUs down at runtime. If no file in `/etc/modprobe.d` sets it, the script writes `/etc/modprobe.d/blackwell-config.conf` and rebuilds the initramfs.
- **Persistence mode on.** Ubuntu starts `nvidia-persistenced` with `--no-persistence-mode`. The script adds the drop-in `/etc/systemd/system/nvidia-persistenced.service.d/10-persistence-mode.conf`, which starts the daemon with `--persistence-mode` at every boot, and restarts the daemon.

## What `runtime` changes

Each setting has an environment variable. Set a variable to an empty value to skip that setting.

| Setting | Variable and default | Undo without rebooting |
|---|---|---|
| GPU power limit | `POWER_LIMIT_W=250` | `sudo nvidia-smi -pl 300` |
| GPU clock lock | `CLOCK_MIN_MHZ=300`, `CLOCK_MAX_MHZ=2000` | `sudo nvidia-smi -rgc` |
| Disable CPU idle states deeper than C1 | `CSTATE_MAX_LATENCY_US=1` | `sudo cpupower idle-set -E` |
| Cap PCIe link speed on chosen root ports | `LINK_CAP_GEN=4`, `LINK_CAP_PORTS="0000:20:01.1 0000:10:01.1"` | write `0` to the port's `cur_state`, see below |

The power limit and clock lock cost throughput. On the original machine the cards ran at about 2280 MHz and 275 W under load before the change, and at about 1950 MHz and 215 W after it.

`LINK_CAP_PORTS` defaults to the two root ports that dropped cards on the original machine. Use `LINK_CAP_PORTS=auto` to cap every root port that has an NVIDIA GPU below it, or `LINK_CAP_PORTS=none` to skip the cap. The cap uses the kernel's per-port link speed control in `/sys/class/thermal/cooling_device*/`, which needs a recent kernel. On an older kernel the script says so and skips the port, and the slot has to be set in the BIOS instead.

To remove the cap from one port without rebooting:

```bash
port=0000:20:01.1
echo 0 | sudo tee "$(dirname "$(grep -l "PCIe_Port_Link_Speed_$port" /sys/class/thermal/cooling_device*/type)")/cur_state"
```

## Read the `status` output for link width

`status` prints the PCIe link of every GPU and marks any card whose link is narrower than both the card and its port support:

```
0000:21:00.0 at 32.0 GT/s PCIe x8, card supports x16, port 0000:20:01.1 supports x16, ASPM Disabled  <-- WIDTH DOWNGRADED: reseat this card and check the slot
```

No setting in this script fixes that. It means some lanes did not train, which points at seating, the slot contacts or the card's edge connector. On the original machine the slot with the downgraded link was also the slot with the most Xid 79 errors.

## BIOS settings on the Pro WS WRX90E-SAGE SE

The script cannot change BIOS settings. The first group of paths was posted by owners of this board on the Level1Techs forum, on BIOS 0404. The second group is from the usual layout of ASUS AMD boards and has not been checked against BIOS 1317, so the names may differ.

Reported by owners of this board:

| Setting | Value | Where | Why |
|---|---|---|---|
| Discrete USB4 Support | Disabled | Advanced > AMD PBS > Discrete USB4 Features | With USB4 on, the board runs out of address space above four GPUs: a fifth card does not work and a sixth stops the board from booting. |
| Power On By PCI-E | Disabled | Advanced > APM Configuration | Stops PCIe devices from waking the machine. |
| Resize BAR Support | Enabled, leave on | Advanced > PCI Subsystem | Large GPU memory mappings need it. |
| Precision Boost Overclock | Disabled | Not stated by the owner. Look under Ai Tweaker, or Advanced > AMD Overclocking. | The board overclocks the CPU by default. One owner measured the CPU at 96 °C under multi-GPU load, and 91 °C with this turned off. |

Not checked against this BIOS:

| Setting | Value | Likely location | Why |
|---|---|---|---|
| Global C-state Control | Disabled | Advanced > AMD CBS > CPU Common Options | Same effect as the script's CPU idle state setting, but permanent. |
| Link speed of each GPU slot | Gen4 | Advanced > Onboard Devices Configuration, one "Link Mode" entry per PCIEX16 slot | Same effect as the script's link speed cap, but permanent. Owners confirm the BIOS can force a generation per slot. |
| ASPM | Disabled | Advanced > AMD CBS > NBIO Common Options, or Advanced > Onboard Devices Configuration | Only needed if `status` shows ASPM enabled on a GPU link. |
| IOMMU and ACS | Disabled | Advanced > AMD CBS > NBIO Common Options | Only for multi-GPU jobs that hang at startup. Two owners of this board fixed such hangs this way. It is unrelated to Xid 79. |

Leave PCIe AER and DPC enabled, in the BIOS and in the kernel. They produce the log lines that show which slot failed.

## Settings deliberately left out

- **`pci=noaer` and similar.** They hide PCIe errors without preventing them.
- **`iommu=off` and `options nvidia_uvm uvm_disable_hmm=1`.** These address peer-to-peer hangs in multi-GPU jobs, which is a different fault.
- **Disabling the GPU firmware (GSP).** Blackwell cards require the open driver, and the open driver requires GSP.

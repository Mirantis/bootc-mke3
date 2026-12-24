# ISO editions 

Mirantis provides two ISO editions - Simple and Generic.

**Simple** is used mostly for demo/test purposes, while **Generic** is considered production-grade solution (although it is still can be used for demo/test purposes).

## Simple 

Simple ISO contains default and quite basic configuration that is already applied to an ISO. Limited customisation options are available in the user space once machine is booted.

Simple ISO considerations:

1. Default login is **bootc-mke3/password**. Once login, you will be immediately forced to change password of the default `bootc-mke3` user.
2. Auto-partitioning is used.
3. Non-interactive installation is used.
4. For network configuration DHCP is selected as default way of setting up the configuration. However, if you don't have DHCP server in the network, you can change network configuration later when you login into the booted machine. [NetworkManager](https://networkmanager.dev/) is used to configure networking.

## Generic

Generic ISO - is a plain ISO that lacks any customisation.

As `bootc-mke3` is based on Rocky Linux, it is using [Anaconda](https://anaconda-installer.readthedocs.io/en/latest/) to perform installation and customisation with the help of Kickstart.

### Memory requirement

The installer runs from the ISO. During the installation, it writes a copy of each image layer to a RAM-backed directory (`/var/tmp`). The largest layer of the `bootc-mke3` image is about 2.5 GB. The machine needs enough RAM for this copy.

| Size of `/var/tmp` in the installer | Minimum RAM | Recommended RAM |
|---|---|---|
| About 70% of the RAM | 4 GB | 8 GB |
| About 20% of the RAM | 13 GB | 16 GB |

To find the row that applies to your ISO, boot the ISO without a kickstart file. Press `Ctrl+Alt+F2` to open a shell. Run `df -h /var/tmp`. Compare the `Size` column with the RAM of the machine. Reboot the machine before you install.

- Mirantis tested the 4 GB minimum with the image `r9.9-mcr29.9.2-mke3.9.8-bare`. A later image with a larger layer can need more RAM.
- The requirement applies only during the installation. After the installation, size the machine according to the [MKE hardware requirements](https://docs.mirantis.com/mke/3.9/common/mke-hw-reqs.html).
- An installation with too little RAM fails with the error `write /var/tmp/container_images_<number>: no space left on device`. The message names a disk, but the cause is the RAM.

To install an ISO with a `/var/tmp` size of about 20% of the RAM on a machine with less than 13 GB of RAM, add this section to the kickstart file. It raises the limit to 70% of the RAM. Mirantis tested it with 4 GB, 6 GB and 8 GB of RAM:

```
%pre --interpreter=/bin/bash
mount -o remount,size=70% /run
%end
```

### Generic image customisation

You can use [kickstart](https://en.wikipedia.org/wiki/Kickstart_(Linux)) to customise Generic `bootc-mke3` image provided by Mirantis. However, some details need to be mentioned:

1. The Generic ISO carries the `bootc-mke3` OCI image inside the installer. Anaconda installs it from there, so the installation does not need a registry. The kickstart file must tell Anaconda where this image is (see item 2).

2. The kickstart provided for customisation **MUST** contain following lines:
```
ostreecontainer --url=<embedded-oci-name> --transport=containers-storage --no-signature-verification

%post
bootc switch --mutate-in-place --transport registry <oci-name>
if [ -c /dev/ttyS0 ]; then
  echo "Install finished" > /dev/ttyS0 || true
fi
%end
```
where:

- `<embedded-oci-name>` is the name of the `bootc-mke3` OCI image that the ISO carries. It is the name of the image in the container storage of the installer. See [Find the embedded image name](#find-the-embedded-image-name).
- `<oci-name>` is the name of the `bootc-mke3` OCI image that the installed machine uses for updates. It has the form `registry.mirantis.com/bootc-mke3/r<rocky-version>-mcr<mcr-version>-mke<mke-version>-bare:<build-tag>`. Example: `registry.mirantis.com/bootc-mke3/r9.8-mcr29.8.0.0-mke3.9.7-bare:20261008-90`. `<build-tag>` is a unique per-build identifier. It is not derived from the version, so it changes between builds, also at the same MCR/MKE/Rocky version. See the [Releases page](https://github.com/Mirantis/bootc-mke3/releases) for the exact current tag. If you do not plan an air-gapped installation or your own image registry, use the same name as `<embedded-oci-name>`.

Verify `<oci-name>`'s cosign signature before putting it in the kickstart
file — see
[Verify bootc-mke3 image signatures](../operations-guide/verify-image-signatures.md).

> [!WARNING]
> It's user's responsibility to add those specific kickstart file lines. If it wasn't done, `bootc-mke3` won't be installed properly.

> [!NOTE]
> Earlier Generic ISOs carried the image as an OCI directory in `/run/install/repo/container`. Their kickstart file used `ostreecontainer --url=/run/install/repo/container --transport=oci`. The current Generic ISO has no such directory. A kickstart file with that line fails on it with an error about a missing image.

#### Find the embedded image name

The Generic ISO carries the `bare` image of the release that published the ISO. The [Releases page](https://github.com/Mirantis/bootc-mke3/releases) lists this image. To find the name:

1. Open the release for the MCR and MKE versions of your ISO. The ISO file name has the form `bootc-mke3-r<rocky-version>-mcr<mcr-version>-mke<mke-version>-bare-generic.iso`.
2. In the section "OCI Images", find the line `(bare)`. Copy the reference without `@sha256:...`. It has the form `registry.mirantis.com/bootc-mke3/r<rocky-version>-mcr<mcr-version>-mke<mke-version>-bare:<build-tag>`. This is `<embedded-oci-name>`.

The ISO link on a release page has no build tag in its file name. A newer release with the same versions can replace that file. Download the ISO from the newest release for your versions, and use the name from the same release.

To check the name on the ISO, run `podman images` in the installer:

1. Boot the Generic ISO without `inst.ks`. Anaconda starts in interactive mode.
2. Press `Ctrl+Alt+F2` to open a shell.
3. Run `podman images`. The `REPOSITORY` and `TAG` columns give the name as `<repository>:<tag>`.

Do not install in this session. Reboot the machine and use the name in the kickstart file.

#### Give the kickstart file to the installer

The default boot entry of the Generic ISO has these kernel parameters:

```
inst.stage2=hd:LABEL=bootc-mke3-Installer console=tty0 inst.text inst.graphical=0 selinux=0 rhgb quiet
```

The entry does **not** contain `inst.ks=`. This is on purpose, because the end user can use different ways of providing the kickstart file, see [this documentation page](https://docs.fedoraproject.org/en-US/fedora/f36/install-guide/advanced/Kickstart_Installations/) for more details. Do not remove the existing parameters. Use one of these ways:

- **Edit the boot entry.** At the boot menu press `e`. Add `inst.ks=<kickstart-file-location>` to the end of the `linux` line. Press `Ctrl+X` to boot. Example locations: `http://<server>/ks.cfg`, or `hd:LABEL=<label>:/ks.cfg` for a file on a second drive or CD-ROM with that volume label.
- **Use a drive with the label `OEMDRV`.** Attach a disk or an ISO with the volume label `OEMDRV` that has the file `ks.cfg` in its root directory. Anaconda loads it without `inst.ks`.
- **Put the kickstart file in the ISO.** On a machine with the `lorax` package, run `mkksiso --ks <kickstart-file> <generic-iso> <new-iso>`. The new ISO has the file and the `inst.ks` parameter.

Anaconda does not ask questions when the kickstart file is complete. The kickstart file wipes the disks that it names. Make sure that you boot the machine that you want to install.

### Common kickstart customisations

The recipes below go in the same kickstart file as the mandatory lines
above, inside its `%post` section (or a second `%post --erroronfail`
block). They cover the two customisations that most often have to happen at
provision time rather than afterwards. For what the image ships and why
these are the supported extension points, see
[Image architecture](image-architecture.md).

#### Preload additional kernel modules

The image loads a fixed module allowlist at boot. Declaring any module your
workloads need beyond that list here makes it present from the node's first
boot, and is required on an image that sets `kernel.modules_disabled=1` —
that latch is one-way, so a module not loaded before it applies cannot be
loaded later by any means. Current images ship `0`. Because this is a
kickstart `%post`, the drop-in is written into the installed tree and the
module is loaded on the node's first boot; the cloud-init path differs —
see [Adding modules](image-architecture.md#adding-modules) for the timing
table and [Kernel modules](image-architecture.md#kernel-modules) for the
allowlist itself.

```
%post --erroronfail
cat > /etc/modules-load.d/site-extra.conf <<'EOF'
nfsd
EOF
%end
```

Because `%post` runs before the installed system has ever booted, the
drop-in is effective on **first boot** — no additional reboot is needed.
`systemd-modules-load.service` reads `/etc/modules-load.d/` and is ordered
`Before=systemd-sysctl.service`, so the modules load while loading is still
permitted. Verify on the booted node with:

```sh
lsmod | grep <module>
```

#### Disable a baked service

Any unit the image ships can be disabled — or masked, if something else
might pull it in — from `%post`:

```
%post --erroronfail
systemctl disable firewalld.service
%end
```

The same pattern (`systemctl disable <unit>` / `systemctl mask <unit>`)
applies to any of the baked units listed in
[Image architecture](image-architecture.md#baked-services).

> [!NOTE]
> For firewalld specifically this is usually unnecessary. Nodes installed
> by the Ansible installer have their firewall managed for them — per-service
> rules from `tasks/mke-open-ports-tasks.yml`, or firewalld disabled
> outright via the `disable_firewalld` variable (see
> [Harden MKE 3 Kubernetes](../operations-guide/harden-mke3-kubernetes.md)).
> Workers that arrive by no-touch join are never touched by the installer,
> so their firewall is configured by the same provisioning payload instead
> (see [Join machines with no-touch join](../operations-guide/join-machines-no-touch.md)).

#### Cloud builds

The cloud-platform builds (AMI/QCOW2) achieve both of the above through
cloud-init `write_files`/`runcmd` instead of kickstart. Worked examples of
both, including the reboot gating needed when a module is added to an
already-running node, are in
[Join machines with no-touch join](../operations-guide/join-machines-no-touch.md).

### Summary

In order to perform a kickstart-based Generic `bootc-mke3` ISO customisation, following actions need to be performed:

1. Create a kickstart file that must contain `bootc-mke3` specific configuration lines (listed in [Generic image customisation](#generic-image-customisation)) along with any user-provided customisation options, such as those in [Common kickstart customisations](#common-kickstart-customisations).
2. Find the name of the image that the ISO carries. Put it in the `ostreecontainer` line. See [Find the embedded image name](#find-the-embedded-image-name).
3. Give the kickstart file to the installer (see [Give the kickstart file to the installer](#give-the-kickstart-file-to-the-installer)). For example, add `inst.ks=<kickstart-file-location>` to the kernel parameters during the boot of the ISO.

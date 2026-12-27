# This project uses AI assistance, reviewed, tested, and maintained by the human maintainer.
# Packagers publishing to Fedora Copr should disclose this in the Copr project description
# per Fedora's AI-Assisted Contributions Policy.

Name:           restic-fleet
Version:        0.0.1
Release:        1%{?dist}
Summary:        Unified CLI for Restic backups, maintenance, stats, and scheduler units

License:        MIT
URL:            https://github.com/obatiuk/restic-fleet
Source0:        %{url}/releases/download/v%{version}/%{name}-v%{version}.tar.gz

BuildArch:      noarch
BuildRequires:  make
BuildRequires:  bash

Requires:       bash >= 4.1
Requires:       restic
Requires:       jq
Requires:       util-linux
Requires:       gawk
Requires:       coreutils

Recommends:     systemd
Recommends:     mosquitto
Recommends:     libnotify
Recommends:     NetworkManager

%description
restic-fleet provides a unified Bash CLI workflow for managing Restic backups,
repository maintenance, statistics, and native scheduler units across Linux
desktops and servers, Synology DSM, and macOS. Repository credentials, backup
definitions, optional MQTT broker settings, and schedules stay in separate
configuration files, with safe locking, binary and permission checks before
loading configs, and opt-in-only retention and integrations.

Note: Developed with AI assistance under human review, testing, and
maintenance.

%prep
# Matches the GitHub Release tarball prefix produced by .github/workflows/release.yml.
%autosetup -n %{name}-v%{version}

%build
# Pure shell scripts and POSIX awk templates; nothing to compile.

%install
%make_install PREFIX=%{_prefix} DATADIR=%{_datadir}
install -d -m 0755 %{buildroot}%{_pkgdocdir}/docs
install -m 0644 README.md CHANGELOG.md %{buildroot}%{_pkgdocdir}/
cp -a docs/examples %{buildroot}%{_pkgdocdir}/docs/examples

%files
%license LICENSE
%doc %{_pkgdocdir}
%{_bindir}/restic-fleet
%{_prefix}/lib/restic-fleet
%{bash_completions_dir}/restic-fleet
%{zsh_completions_dir}/_restic-fleet
%{fish_completions_dir}/restic-fleet.fish

%changelog
* Sat Dec 26 2026 Oleksii Batiuk <oleksii.batiuk@gmail.com> - 0.0.1-1
- Initial RPM package for restic-fleet 0.0.1

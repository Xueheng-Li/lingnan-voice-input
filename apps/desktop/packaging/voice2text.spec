# The workflow compiles the native binary before staging the three sources.
%global debug_package %{nil}
Name:           voice2text
Version:        %{package_version}
Release:        1
Summary:        Lingnan Voice Input desktop dictation
License:        MIT
URL:            https://github.com/Xueheng-Li/lingnan-voice-input
Source0:        lingnan-voice-desktop
Source1:        lingnan-voice-input.desktop
Source2:        LICENSE
Requires:       libX11-xcb libXcursor libXi libXrandr libxkbcommon-x11 libwayland-client fontconfig
Recommends:     at-spi2-core xdg-desktop-portal

%description
Dictate into desktop applications using a local or remote ASR service.

%install
install -Dm755 %{SOURCE0} %{buildroot}%{_bindir}/lingnan-voice-desktop
install -Dm644 %{SOURCE1} %{buildroot}%{_datadir}/applications/lingnan-voice-input.desktop
install -Dm644 %{SOURCE2} %{buildroot}%{_datadir}/licenses/%{name}/LICENSE

%files
%{_bindir}/lingnan-voice-desktop
%{_datadir}/applications/lingnan-voice-input.desktop
%license %{_datadir}/licenses/%{name}/

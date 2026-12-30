{ pkgs }: pkgs.writeShellApplication {
  name = "windows-profile";
  text = ''
    powershell=/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe
    [ -x "$powershell" ] && [ -x /sbin/wslpath ] || exit 1
    profile=$("$powershell" -NoProfile -NonInteractive -Command \
      '[Console]::OutputEncoding = [Text.Encoding]::UTF8; [Environment]::GetFolderPath("UserProfile")' |
      tr -d '\r')
    [ -n "$profile" ] || exit 1
    /sbin/wslpath -u "$profile"
  '';
}

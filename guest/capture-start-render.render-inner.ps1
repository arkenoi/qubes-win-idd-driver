$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Start-Sleep -Milliseconds 1500
Add-Type -Namespace W -Name K -MemberDefinition @"
[DllImport("user32.dll")] public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);
"@
[W.K]::keybd_event(0x5B,0,0,[UIntPtr]::Zero); Start-Sleep -Milliseconds 80; [W.K]::keybd_event(0x5B,0,2,[UIntPtr]::Zero)   # VK_LWIN: the proven opener
Start-Sleep -Milliseconds 2500                            # let it animate in
$b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
$bmp = New-Object System.Drawing.Bitmap($b.Width, $b.Height)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.CopyFromScreen($b.X, $b.Y, 0, 0, $bmp.Size)
$small = New-Object System.Drawing.Bitmap($bmp, [int]($b.Width/3), [int]($b.Height/3))
$small.Save('C:\toastprobe\start-render.png', [System.Drawing.Imaging.ImageFormat]::Png)
# what the shell says about its own windows, sampled while Start is still open
$rows = @()
foreach ($n in 'StartMenuExperienceHost','ShellExperienceHost','SearchHost') {
    foreach ($p in Get-Process $n -ErrorAction SilentlyContinue) {
        $rows += ("{0} pid={1} main=0x{2:X}" -f $n, $p.Id, $p.MainWindowHandle.ToInt64())
    }
}
$rows | Set-Content 'C:\toastprobe\start-render.txt'
Add-Content 'C:\toastprobe\start-render.txt' ("captured " + (Get-Date).ToString('HH:mm:ss.fff'))

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = (Resolve-Path "$PSScriptRoot/../..").Path
Set-Location $root
function Run([string]$exe, [string[]]$arguments) {
    & $exe @arguments
    if ($LASTEXITCODE -ne 0) { throw "$exe failed ($LASTEXITCODE)" }
}
function Edit([string]$file, [scriptblock]$transform) {
    $editTarget = Join-Path $root $file
    [IO.File]::WriteAllText($editTarget, (& $transform ([IO.File]::ReadAllText($editTarget))), [Text.UTF8Encoding]::new($false))
}
$vcpkg = Join-Path $env:VCPKG_INSTALLATION_ROOT 'vcpkg.exe'
# Reuse the tested vcpkg MSVC build recipe, but pin Xapian and apply the Recoll author's patch.
$overlay = Join-Path $env:RUNNER_TEMP 'recoll-vcpkg-overlay'
$xport = Join-Path $overlay 'xapian'
New-Item -ItemType Directory -Force $xport | Out-Null
Copy-Item (Join-Path $env:VCPKG_INSTALLATION_ROOT 'ports/xapian/*') $xport -Recurse -Force
$xarchive = Join-Path $env:RUNNER_TEMP 'xapian-core-1.4.31.tar.xz'
$expected = 'fecf609ea2efdc8a64be369715aac733336a11f7480a6545244964ae6bc80811'
foreach ($url in @('https://oligarchy.co.uk/xapian/1.4.31/xapian-core-1.4.31.tar.xz','https://ftp.lfs-matrix.net/pub/blfs/conglomeration/xapian/xapian-core-1.4.31.tar.xz','https://mirror.freedif.org/pub/blfs/conglomeration/xapian/xapian-core-1.4.31.tar.xz')) {
    try {
        Invoke-WebRequest $url -OutFile $xarchive -TimeoutSec 120
        if ((Get-FileHash $xarchive -Algorithm SHA256).Hash -ne $expected) { throw 'Xapian SHA256 mismatch' }
        break
    } catch {
        Write-Warning "Xapian download failed: $_"
        Remove-Item $xarchive -Force -ErrorAction SilentlyContinue
    }
}
if (!(Test-Path $xarchive)) { throw 'Unable to obtain verified Xapian 1.4.31 source' }
$xpatch = Join-Path $env:RUNNER_TEMP 'xapian-unicode.patch'
Invoke-WebRequest 'https://framagit.org/medoc92/xapian-core-unicode-filenames/-/raw/ddf686fb5e001e841127426f4b15eab3f504e92d/xapian-core-unicode-filenames.patch' -OutFile $xpatch
if ((Get-FileHash $xpatch -Algorithm SHA256).Hash -ne '5d1f76265da0c5b199de23ef31d6ec897a0273d49025b66e704baecfb1d15cb7') { throw 'Original Recoll Unicode patch SHA256 mismatch' }
# The release tarball is rooted at xapian-core, not the parent Git repository.
$patchText = [IO.File]::ReadAllText($xpatch)
$patchText = [regex]::Replace($patchText, '(?m)^(diff --git a/|--- a/|\+\+\+ b/)xapian-core/', '$1')
$patchText = [regex]::Replace($patchText, '(?m)^(diff --git .* b/)xapian-core/', '$1')
[IO.File]::WriteAllText((Join-Path $xport 'recoll-unicode.patch'), $patchText, [Text.UTF8Encoding]::new($false))
# Refresh the vcpkg zlib detection patch for Xapian 1.4.31 (zlib probing moved out of the backend case).
$configurePatch = @'
diff --git a/configure.ac b/configure.ac
--- a/configure.ac
+++ b/configure.ac
@@ -837,24 +837,10 @@
 esac
 XAPIAN_BACKEND_ENABLE([remote], [$default_enable_backend_remote], [yes (except for MSDOS)])
 
-save_LIBS=$LIBS
-LIBS=
-dnl We use zlib in stemtest for reading compressed word lists, and for
-dnl compressing tags in chert and glass.
-
-dnl Check for zlib.h.
-AC_CHECK_HEADERS([zlib.h], [], [
-  AC_MSG_ERROR([zlib.h not found - required for chert and glass (you may need to install the zlib1g-dev or zlib-devel package)])
-  ], [ ])
-
-dnl Check for zlibVersion - normally it's in -lz but the mingw build needs -lzlib or -lzdll.
-AC_SEARCH_LIBS([zlibVersion], [z zlib zdll], [], [
-  AC_MSG_ERROR([zlibVersion() not found in -lz, -lzlib, or -lzdll - required for glass (you may need to install the zlib1g-dev or zlib-devel package)])
-  ])
-
-ZLIB_LIBS=$LIBS
-AC_SUBST([ZLIB_LIBS])
-LIBS=$save_LIBS
+dnl Resolve zlib using the vcpkg pkg-config metadata for MSVC.
+PKG_CHECK_MODULES([ZLIB], [zlib], [], [AC_MSG_ERROR([zlib library not found])])
+CPPFLAGS="$CPPFLAGS $ZLIB_CFLAGS"
+AC_SUBST([ZLIB_LIBS])
 
 dnl Save and empty LIBS while we probe for libraries to link libxapian against
 dnl so we can just use AC_SEARCH_LIBS then copy LIBS to XAPIAN_LIBS and restore
'@
[IO.File]::WriteAllText((Join-Path $xport 'configure.diff'), ($configurePatch.Replace("`r`n", "`n").TrimEnd("`r", "`n") + "`n"), [Text.UTF8Encoding]::new($false))
$manifestPath = Join-Path $xport 'vcpkg.json'
$xm = Get-Content $manifestPath -Raw | ConvertFrom-Json
$xm.version = '1.4.31'
$xm.'port-version' = 0
$xm | ConvertTo-Json -Depth 20 | Set-Content $manifestPath -Encoding utf8NoBOM
$portPath = Join-Path $xport 'portfile.cmake'
$recipe = [IO.File]::ReadAllText($portPath)
$sha512 = (Get-FileHash $xarchive -Algorithm SHA512).Hash.ToLowerInvariant()
$shaPattern = '(?im)^[ \t]*SHA512[ \t]+[0-9a-f]{128}[ \t]*\r?$'
if ([regex]::Matches($recipe, $shaPattern).Count -ne 1) { throw 'Unexpected Xapian SHA512 recipe layout' }
$recipe = [regex]::Replace($recipe, $shaPattern, "    SHA512 $sha512")
if ($recipe -notmatch ('(?im)^[ \t]*SHA512[ \t]+' + $sha512 + '[ \t]*\r?$')) { throw 'Failed to set Xapian recipe SHA512' }
# Seed vcpkg's verified download cache; the recipe still checks SHA512.
$downloads = Join-Path $env:VCPKG_INSTALLATION_ROOT 'downloads'
New-Item -ItemType Directory -Force $downloads | Out-Null
Copy-Item $xarchive (Join-Path $downloads 'xapian-core-1.4.31.tar.xz') -Force
if ($recipe -notmatch 'PATCHES\s+configure\.diff') { throw 'Unexpected vcpkg Xapian recipe layout' }
$patchPattern = '(?m)^([ \t]*)configure\.diff[ \t]*\r?$'
if ([regex]::Matches($recipe, $patchPattern).Count -ne 1) { throw 'Unexpected configure.diff entry' }
$recipe = [regex]::Replace($recipe, $patchPattern, ('        recoll-unicode.patch' + [Environment]::NewLine + '        configure.diff'))
if ($recipe -notmatch '(?m)^\s*recoll-unicode\.patch\s*$') { throw 'Failed to register Unicode patch in recipe' }
[IO.File]::WriteAllText($portPath, $recipe, [Text.UTF8Encoding]::new($false))
Run $vcpkg @('install','xapian:x64-windows','zlib:x64-windows','libxml2:x64-windows','libxslt:x64-windows','libiconv:x64-windows','libmagic:x64-windows',"--overlay-ports=$overlay",'--clean-after-build')
$dep = (Join-Path $env:VCPKG_INSTALLATION_ROOT 'installed/x64-windows').Replace('\','/')
$xversion = Get-Content "$dep/include/xapian/version.h" -Raw
if ($xversion -notmatch '(?m)^\s*#\s*define\s+XAPIAN_VERSION\s+"1\.4\.31"') { throw 'Expected Xapian 1.4.31 headers' }
Write-Host 'Using Xapian 1.4.31 with verified Recoll Unicode patch'
$kit = 'Desktop_Qt_6_8_2_MSVC2022_64bit-Release'
# vcpkg's libxml2 headers are installed below include/libxml2, unlike the upstream SDK.
$includeDirs = @("$dep/include")
foreach ($header in @('libxml/parser.h','libxslt/xslt.h','magic.h','xapian.h','zlib.h','iconv.h')) {
    $candidate = @("$dep/include", "$dep/include/libxml2", "$dep/include/libxslt") | Where-Object { Test-Path (Join-Path $_ $header) } | Select-Object -First 1
    if (!$candidate) { throw "Missing required header $header under $dep/include" }
    $includeDirs += $candidate
    Write-Host "Dependency header $header : $candidate"
}
$includeDirs = @($includeDirs | Select-Object -Unique)
Get-ChildItem "$dep/lib" -Filter '*.lib' | ForEach-Object { Write-Host "Installed library: $($_.Name)" }
Copy-Item src/common/autoconfig-win.h src/common/autoconfig.h -Force
Edit 'src/common/autoconfig.h' { param($s) $s.Replace('#define ICONV_CONST','#define ICONV_CONST ').Replace('#define RCL_USE_ASPELL 1','#undef RCL_USE_ASPELL') }
# Synchronize the Windows backtick definition with the release header.
$header = Get-Content src/utils/execmd.h -Raw
$decl = [regex]::Match($header, '(?s)\bstatic\s+bool\s+backtick\s*\(([^;]*?)\)\s*;')
if (!$decl.Success) { throw 'Cannot locate ExecCmd::backtick declaration' }
$signature = $decl.Groups[1].Value.Trim()
$signature = $signature -replace '(\w+)\s*,', 'cmd,' -replace '(\w+)\s*\z', 'out'
Edit 'src/windows/execmd_w.cpp' {
    param($s)
    $pattern = '(?s)\bbool\s+ExecCmd::backtick\s*\([^)]*\)'
    if ([regex]::Matches($s, $pattern).Count -ne 1) { throw 'Unexpected Windows backtick definition' }
    Write-Host "Windows backtick signature: $signature"
    [regex]::Replace($s, $pattern, "bool ExecCmd::backtick($signature)")
}
Copy-Item src/qtgui/recoll.pro.in src/qtgui/recoll.pro -Force
$nl = [Environment]::NewLine
$manifest = Join-Path $root 'packaging/windows/utf8.manifest'
@'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <application xmlns="urn:schemas-microsoft-com:asm.v3">
    <windowsSettings>
      <activeCodePage xmlns="http://schemas.microsoft.com/SMI/2019/WindowsSettings">UTF-8</activeCodePage>
    </windowsSettings>
  </application>
</assembly>
'@ | Set-Content $manifest -Encoding UTF8
foreach ($p in @('src/qmake/librecoll.pro','src/qmake/recollindex.pro','src/qmake/recollq.pro','src/qtgui/recoll.pro')) {
    Edit $p {
        param($s)
        $lines = $s -split '\r?\n'
        $lines = $lines | Where-Object {
            $_ -notmatch '\$\$RECOLLDEPS/(?:msvc/)?(?:xapian-core|zlib-1\.2\.11|libxslt|libxml2|wlibiconv|libmagic|regex)' -and
            $_ -notmatch '\$\$PWD/(?:\.\./qmake/)?build/libxapian/' -and
            $_ -notmatch '^\s*DEFINES \+= USING_STATIC_LIBICONV'
        }
        $s = $lines -join $nl
        $s = $s -replace '(?m)^(\s*INCLUDEPATH \+= ../windows)\s*\\[ \t]*$', '$1'
        if ($p -eq 'src/qtgui/recoll.pro') {
            $s = $s -replace '(?m)^@.*$', ''
            $s = $s.Replace('@srcdir@','.')
        }
        $s += $nl + 'win32 {' + $nl
        foreach ($inc in $includeDirs) { $s += ' INCLUDEPATH += "' + $inc.Replace('\','/') + '"' + $nl }
        if ($p -ne 'src/qmake/librecoll.pro') {
            foreach ($group in @('xapian,libxapian','libxml2,xml2','libxslt,xslt','iconv,libiconv','zlib,zlib1,libz,z','magic,libmagic')) {
                $f = $null
                foreach ($name in $group.Split(',')) {
                    $f = Get-ChildItem "$dep/lib" -Filter "$name.lib" | Select-Object -First 1
                    if ($f) { break }
                }
                if (!$f) { Get-ChildItem "$dep/lib" -Filter "*.lib" | ForEach-Object { Write-Host $_.Name }; throw "Missing dependency: $group" }
                $s += ' LIBS += "' + $f.FullName.Replace('\','/') + '"' + $nl
            }
            $s += ' QMAKE_LFLAGS += /MANIFEST:EMBED /MANIFESTINPUT:"' + $manifest.Replace('\','/') + '"' + $nl
        }
        $s += ' QMAKE_CXXFLAGS += /utf-8' + $nl + '}' + $nl
        $s
    }
}
$projects = @(
    @{project='src/qmake/librecoll.pro'; out="src/qmake/build/librecoll/$kit"},
    @{project='src/qmake/recollindex.pro'; out="src/qmake/build/recollindex/$kit"},
    @{project='src/qmake/recollq.pro'; out="src/qmake/build/recollq/$kit"},
    @{project='src/qmake/rclstartw.pro'; out="src/qmake/build/rclstartw/$kit"},
    @{project='src/qtgui/recoll.pro'; out="src/qtgui/build/$kit"}
)
foreach ($entry in $projects) {
    $out = Join-Path $root $entry.out
    New-Item -ItemType Directory -Force $out | Out-Null
    Push-Location $out
    try {
        Run 'qmake.exe' @((Join-Path $root $entry.project),'-spec','win32-msvc','CONFIG+=release','CONFIG-=debug')
        Run 'nmake.exe' @('release')
    } finally { Pop-Location }
}
$stage = Join-Path $root 'dist/recoll'
$share = Join-Path $stage 'Share'
$filters = Join-Path $share 'filters'
foreach ($dir in @($stage,$filters,"$share/examples/windows","$share/images","$share/translations")) { New-Item -ItemType Directory -Force $dir | Out-Null }
foreach ($name in @('recollindex','recollq','rclstartw')) { Copy-Item "src/qmake/build/$name/$kit/release/$name.exe" $stage }
Copy-Item "src/qtgui/build/$kit/release/recoll.exe" $stage
Copy-Item "$dep/bin/*.dll" $stage
$magicHeader = Join-Path $dep 'include/magic.h'
if (!(Test-Path $magicHeader)) { throw "libmagic header missing after vcpkg install: $magicHeader" }
$magicDictionary = Get-ChildItem (Join-Path $dep 'share') -Filter 'magic.mgc' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
if (!$magicDictionary) { throw 'libmagic magic.mgc dictionary missing after vcpkg install' }
Copy-Item $magicDictionary.FullName (Join-Path $share 'magic.mgc') -Force
$magicLibrary = Get-ChildItem (Join-Path $dep 'lib') -Filter '*magic*.lib' | Select-Object -First 1
if (!$magicLibrary) { throw 'libmagic import/static library missing after vcpkg install' }
Write-Host "Using libmagic header: $magicHeader"
Write-Host "Using libmagic library: $($magicLibrary.FullName)"
Write-Host "Using libmagic dictionary: $($magicDictionary.FullName)"
Copy-Item src/sampleconf/* "$share/examples" -Recurse -Force
Copy-Item src/windows/recoll.conf,src/windows/mimeconf,src/windows/mimeview "$share/examples/windows"
Copy-Item src/filters/* $filters -Recurse -Force
Copy-Item src/python/recoll/recoll/rclconfig.py,src/python/recoll/recoll/conftree.py $filters
Copy-Item src/qtgui/mtpics/* "$share/images" -Recurse -Force
Copy-Item src/desktop/recoll.ico $share
Copy-Item src/COPYING "$stage/COPYING.txt"
Get-ChildItem "src/qtgui/build/$kit" -Filter '*.qm' -Recurse | Copy-Item -Destination "$share/translations" -Force
Run 'windeployqt.exe' @('--release','--compiler-runtime',"$stage/recoll.exe")
# Bundle the same full CPython runtime used by the filter scripts, including pip and site-packages.
$hostPython = (Get-Command python.exe).Source
$hostPythonRoot = Split-Path $hostPython
Run $hostPython @('-m','pip','install','--disable-pip-version-check','lxml','olefile','pillow')
New-Item -ItemType Directory -Force "$filters/python" | Out-Null
Copy-Item "$hostPythonRoot/*" "$filters/python" -Recurse -Force
Run "$filters/python/python.exe" @('-c','import lxml, olefile, PIL; print("Bundled Python filters: OK")')
# Isolated PDF and OCR utilities.
$tools = Join-Path $env:RUNNER_TEMP 'recoll-tools'
Run 'conda.exe' @('create','-y','-p',$tools,'-c','conda-forge','--override-channels','poppler','tesseract')
$poppler = "$filters/poppler"
New-Item -ItemType Directory -Force "$poppler/Library/bin","$poppler/Library/share" | Out-Null
Copy-Item "$tools/Library/bin/*.dll" "$poppler/Library/bin"
foreach ($tool in @('pdfinfo','pdftotext','pdftoppm','pdftocairo','pdftohtml','pdfdetach','tesseract')) {
    Copy-Item "$tools/Library/bin/$tool.exe" "$poppler/Library/bin"
}
if (Test-Path "$tools/Library/share/poppler") { Copy-Item "$tools/Library/share/poppler" "$poppler/Library/share" -Recurse }
New-Item -ItemType Directory -Force "$poppler/Library/share/tessdata" | Out-Null
foreach ($lang in @('rus','eng','osd')) {
    Invoke-WebRequest "https://raw.githubusercontent.com/tesseract-ocr/tessdata_fast/4.1.0/$lang.traineddata" -OutFile "$poppler/Library/share/tessdata/$lang.traineddata"
}
Edit 'dist/recoll/Share/filters/rclocrtesseract.py' {
    param($s)
    $s.Replace('rclexecm.which("tesseract")','rclexecm.which(popplerdir + "tesseract") or rclexecm.which("tesseract")').Replace('import os','import os' + $nl + 'if os.name == "nt":' + $nl + '    os.environ.setdefault("TESSDATA_PREFIX", os.path.join(os.path.dirname(__file__), "poppler", "Library", "share", "tessdata"))')
}
Add-Content "$share/examples/windows/recoll.conf" @"

pdfocr = 1
pdfforceocr = 0
ocrprogs = tesseract
tesseractlang = rus+eng
indexstemminglanguages = russian english
"@
$env:TESSDATA_PREFIX = "$poppler/Library/share/tessdata"
Run "$poppler/Library/bin/tesseract.exe" @('--list-langs')
Run "$poppler/Library/bin/pdftotext.exe" @('-v')
# Verify an index and a filename containing Cyrillic, on an isolated fixture.
$test = Join-Path $env:RUNNER_TEMP 'проверка-recoll'
$cfg = Join-Path $test 'настройки'
$docs = Join-Path $test 'документы'
New-Item -ItemType Directory -Force $cfg,$docs | Out-Null
'проверка персональных данных uniquerecolltoken' | Set-Content "$docs/согласие.txt" -Encoding utf8
$ocrFixture = @'
import os, sys
from PIL import Image, ImageDraw, ImageFont
outdir = sys.argv[1]
image = Image.new("RGB", (1900, 420), "white")
draw = ImageDraw.Draw(image)
font = ImageFont.truetype(r"C:\Windows\Fonts\arial.ttf", 68)
draw.text((45, 90), "Проверка распознавания персональных данных", fill="black", font=font)
draw.text((45, 210), "Recoll OCR fixture 2026", fill="black", font=font)
png = os.path.join(outdir, "ocr-fixture.png")
image.save(png)
image.save(os.path.join(outdir, "скан согласия.pdf"), "PDF", resolution=180)
'@
$ocrFixture | Set-Content "$test/create-ocr-fixture.py" -Encoding utf8
Run "$filters/python/python.exe" @("$test/create-ocr-fixture.py",$docs)
# Feed the image through a binary stream to avoid the Windows narrow argv path conversion.
$ocrText = & "$filters/python/python.exe" -c 'import subprocess,sys; p=subprocess.run([sys.argv[1],"stdin","stdout","-l","rus+eng"],input=open(sys.argv[2],"rb").read(),stdout=subprocess.PIPE); sys.stdout.buffer.write(p.stdout); sys.exit(p.returncode)' "$poppler/Library/bin/tesseract.exe" "$docs/ocr-fixture.png"
if ($LASTEXITCODE -ne 0 -or ($ocrText -join ' ') -notmatch 'персональных') { throw "Tesseract Russian OCR smoke test failed: $ocrText" }
@"
topdirs = "$($docs.Replace('\','/'))"
pdfocr = 1
ocrprogs = tesseract
tesseractlang = rus+eng
tesseractcmd = $($poppler.Replace('\','/'))/Library/bin/tesseract.exe
indexstemminglanguages = russian english
"@ | Set-Content "$cfg/recoll.conf" -Encoding utf8
$env:PATH = "$filters/python;$poppler/Library/bin;$env:PATH"
Run "$stage/recollindex.exe" @('-c',$cfg)
$result = & "$stage/recollq.exe" -c $cfg uniquerecolltoken
if ($LASTEXITCODE -ne 0 -or ($result -join $nl) -notmatch 'согласие|%D1%81') { throw "Cyrillic index/search smoke test failed: $result" }
$ocrResult = & "$stage/recollq.exe" -c $cfg распознавания
if ($LASTEXITCODE -ne 0 -or !$ocrResult -or ($ocrResult -join $nl) -notmatch 'скан|%D1%81%D0%BA%D0%B0%D0%BD') { throw "Recoll scanned-PDF OCR integration test failed: $ocrResult" }
$version = (Get-Content src/RECOLL-VERSION.txt -Raw).Trim()
$version = "$version-ci.$env:GITHUB_RUN_NUMBER"
$iss = @"
[Setup]
AppId={{E9BC39EC-0E3D-4DDA-8DA0-FDB8ED16DC8D}
AppName=Recoll
AppVersion=$version
AppPublisher=TeenKode (community build)
DefaultDirName={autopf}\Recoll
DefaultGroupName=Recoll
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=admin
OutputDir=$root\dist
OutputBaseFilename=recoll-$version-win64-setup
Compression=lzma2
SolidCompression=yes
LicenseFile=$stage\COPYING.txt
[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"
Name: "russian"; MessagesFile: "compiler:Languages\Russian.isl"
[Files]
Source: "$stage\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
[Icons]
Name: "{group}\Recoll"; Filename: "{app}\recoll.exe"
[Run]
Filename: "{app}\recoll.exe"; Description: "Launch Recoll"; Flags: nowait postinstall skipifsilent
"@
$iss | Set-Content "$root/dist/recoll.iss" -Encoding UTF8
Run "${env:ProgramFiles(x86)}/Inno Setup 6/ISCC.exe" @("$root/dist/recoll.iss")

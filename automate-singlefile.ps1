param(
  [string]$zipPath = "G:\Meu Drive\SITE\dmusic-hub-main.zip"
)

function Write-Log { param($m) Write-Host "[*] $m" }

# Check prerequisites
Write-Log "Verificando prÃ©-requisitos..."
if (-not (Get-Command npm -ErrorAction SilentlyContinue)) {
  Write-Host "ERRO: npm nÃ£o foi encontrado no PATH. Instale Node.js (inclui npm) e rode novamente." -ForegroundColor Red
  exit 1
}

if (-not (Test-Path $zipPath)) {
  Write-Host "ERRO: arquivo zip nÃ£o encontrado em: $zipPath" -ForegroundColor Red
  exit 1
}

# Compute extract directory
$zipFileName = [System.IO.Path]::GetFileNameWithoutExtension($zipPath)
$zipParent = Split-Path -Parent $zipPath
$extractDir = Join-Path $zipParent $zipFileName

Write-Log "Extraindo zip para: $extractDir"
if (Test-Path $extractDir) {
  Write-Log "Pasta de destino jÃ¡ existe â€” os arquivos serÃ£o sobrescritos (Expand-Archive -Force)."
}
Try {
  Expand-Archive -LiteralPath $zipPath -DestinationPath $extractDir -Force
} Catch {
  Write-Host "Falha ao extrair zip: $_" -ForegroundColor Red
  exit 1
}

Set-Location $extractDir

# Check package.json
if (-not (Test-Path "package.json")) {
  Write-Host "ERRO: package.json nÃ£o encontrado em $extractDir. Abra a pasta correta do projeto." -ForegroundColor Red
  exit 1
}

# Install dependencies
Write-Log "Instalando dependÃªncias npm (npm install)..."
npm install

# Install vite-plugin-singlefile as dev dep
Write-Log "Instalando vite-plugin-singlefile..."
npm install -D vite-plugin-singlefile

# Backup existing vite.config.ts if present and write a new one
$viteConfigPath = Join-Path $extractDir "vite.config.ts"
if (Test-Path $viteConfigPath) {
  Copy-Item $viteConfigPath "${viteConfigPath}.bak" -Force
  Write-Log "Backup criado: ${viteConfigPath}.bak"
}

# NOTE: use single-quoted here-string to avoid accidental interpolation/parsing
$viteConfigContent = @'
import { defineConfig } from 'vite'
import react from '@vitejs/plugin-react'
import viteSingleFile from 'vite-plugin-singlefile'

export default defineConfig({
  base: './',
  plugins: [
    react(),
    viteSingleFile()
  ],
  build: {
    assetsInlineLimit: 200 * 1024, // 200 KB
    rollupOptions: {
      output: {
        inlineDynamicImports: true
      }
    }
  }
})
'@

Write-Log "Escrevendo vite.config.ts..."
$viteConfigContent | Out-File -FilePath $viteConfigPath -Encoding utf8

# Prepare fonts and styles folders
$fontsDir = Join-Path $extractDir "src\assets\fonts"
$stylesDir = Join-Path $extractDir "src\styles"
New-Item -ItemType Directory -Force -Path $fontsDir | Out-Null
New-Item -ItemType Directory -Force -Path $stylesDir | Out-Null

# Parse index.html for Google Fonts links and dynamic injection
$indexPath = Join-Path $extractDir "index.html"
if (-not (Test-Path $indexPath)) {
  Write-Host "ERRO: index.html nÃ£o encontrado na raiz do projeto." -ForegroundColor Red
  exit 1
}
$html = Get-Content -Raw -Path $indexPath -ErrorAction Stop

# Find fonts.googleapis.com CSS URLs
$googleCssPattern = "https?://fonts\.googleapis\.com/css2\?[^""'>\s]+"
[regex]$re = $googleCssPattern
$matches = [regex]::Matches($html, $re) | ForEach-Object { $_.Value } | Select-Object -Unique

if ($matches.Count -eq 0) {
  Write-Log "Nenhum link direto para fonts.googleapis.com encontrado. Tentando detectar carregamento dinÃ¢mico..."
  # try to find script that injects fonts.googleapis.com strings
  if ($html -match "fonts\.googleapis\.com") {
    Write-Log "Encontrado carregamento dinÃ¢mico de Google Fonts no index.html."
    # extract quoted URLs inside the script
    [regex]$uRe = "'https?://fonts\.googleapis\.com/[^']+'|\"https?://fonts\.googleapis\.com/[^\"]+\""
    $dMatches = [regex]::Matches($html, $uRe) | ForEach-Object { $_.Value.Trim("'`"'"") } | Select-Object -Unique
    $matches = $dMatches
  }
}

if ($matches.Count -eq 0) {
  Write-Log "NÃ£o foram detectadas URLs do Google Fonts automaticamente. O script continuarÃ¡, mas vocÃª poderÃ¡ precisar adicionar fontes manualmente."
} else {
  Write-Log "URLs Google Fonts detectadas:"
  $matches | ForEach-Object { Write-Host "  $_" }

  $fontFaceBlocks = @()

  foreach ($url in $matches) {
    Write-Log "Solicitando CSS: $url"

    Try {
      # Use a browser-like user-agent
      $headers = @{ "User-Agent" = "Mozilla/5.0 (Windows NT 10.0; Win64; x64)" }
      $resp = Invoke-WebRequest -Uri $url -Headers $headers -UseBasicParsing -ErrorAction Stop
      $css = $resp.Content
    } Catch {
      Write-Host "Falha ao baixar CSS do Google Fonts: $url -- $_" -ForegroundColor Yellow
      continue
    }

    # Split into @font-face blocks
    $blocks = ($css -split "@font-face") | Where-Object { $_.Trim().Length -gt 0 } 
    foreach ($b in $blocks) {
      $block = "@font-face" + $b
      # extract family, weight, style, and woff2 url(s)
      $family = ""
      $weight = ""
      $style = "normal"
      if ($block -match "font-family:\s*'([^']+)'") { $family = $matches = $Matches[1] }
      if ($block -match "font-weight:\s*([0-9]+)") { $weight = $matches = $Matches[1] }
      if ($block -match "font-style:\s*([a-zA-Z]+)") { $style = $matches = $Matches[1] }
      # find all woff2 URLs
      [regex]$woffRe = "url\((https?://fonts\.gstatic\.com/[^\)]+)\)"
      $uMatches = [regex]::Matches($block, $woffRe) | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique
      foreach ($u in $uMatches) {
        # create filename
        $uri = [uri]$u
        $leaf = [System.IO.Path]::GetFileName($uri.AbsolutePath)
        # try to create friendly name
        $safeFamily = if ($family) { ($family -replace '\s+','-') } else { "font" }
        $fname = "$safeFamily-$weight-$leaf"
        $fname = $fname -replace '[^\w\.-]', '-'
        $outPath = Join-Path $fontsDir $fname
        if (-not (Test-Path $outPath)) {
          Write-Log "Baixando fonte: $u -> $outPath"
          Try {
            Invoke-WebRequest -Uri $u -OutFile $outPath -Headers $headers -UseBasicParsing -ErrorAction Stop
          } Catch {
            Write-Host "Falha ao baixar $u : $_" -ForegroundColor Yellow
            continue
          }
        } else {
          Write-Log "Fonte jÃ¡ existe: $outPath"
        }
        # store block info for writing fonts.css
        $fontFaceBlocks += [PSCustomObject]@{
          Family = $family
          Weight = $weight
          Style  = $style
          SrcLocal = $outPath
          SrcFileName = $fname
          Format = "woff2"
        }
      }
    }
  }

  if ($fontFaceBlocks.Count -gt 0) {
    # Build src/styles/fonts.css
    $fontsCssPath = Join-Path $stylesDir "fonts.css"
    Write-Log "Gerando $fontsCssPath ..."
    $cssOut = ""
    foreach ($fb in $fontFaceBlocks | Sort-Object Family,Weight) {
      $relPath = (Join-Path "../assets/fonts" $fb.SrcFileName) -replace '\\','/'
      $cssOut += @"
@font-face {
  font-family: '$($fb.Family)';
  font-style: $($fb.Style);
  font-weight: $($fb.Weight);
  src: url('$relPath') format('woff2');
  font-display: swap;
}

"@
    }
    $cssOut | Out-File -FilePath $fontsCssPath -Encoding utf8
    Write-Log "fonts.css criado com $($fontFaceBlocks.Count) entradas."
  } else {
    Write-Log "Nenhuma fonte foi baixada (fontFaceBlocks vazio)."
  }
}

# Remove Google Fonts <link> tags and dynamic script from index.html
Write-Log "Removendo links e scripts externos de Google Fonts em index.html (se existirem)..."
$originalHtml = $html
# Remove <link ...fonts.googleapis.com...>
$html = ([regex]::Replace($html, '<link[^>]+fonts\.googleapis\.com[^>]*>', '', 'IgnoreCase'))
# Remove <noscript> blocks that reference fonts.googleapis.com
$html = ([regex]::Replace($html, '<noscript>.*?fonts\.googleapis\.com.*?</noscript>', '', 'Singleline,IgnoreCase'))
# Remove scripts that contain 'fonts.googleapis.com' or requestAnimationFrame injection referencing fonts
$html = ([regex]::Replace($html, '<script[^>]*>.*?fonts\.googleapis\.com.*?</script>', '', 'Singleline,IgnoreCase'))
$html = ([regex]::Replace($html, '<script[^>]*>.*?requestAnimationFrame.*?fonts.*?</script>', '', 'Singleline,IgnoreCase'))

if ($html -ne $originalHtml) {
  Copy-Item $indexPath "${indexPath}.bak" -Force
  $html | Out-File -FilePath $indexPath -Encoding utf8
  Write-Log "index.html atualizado (backup: index.html.bak)."
} else {
  Write-Log "Nenhuma modificaÃ§Ã£o necessÃ¡ria em index.html."
}

# Ensure src/main.tsx imports fonts.css
$mainTsx = Join-Path $extractDir "src\main.tsx"
if (Test-Path $mainTsx) {
  $mainContent = Get-Content -Raw -Path $mainTsx
  if ($mainContent -notmatch "import\s+['""]\.\/styles\/fonts\.css['""]") {
    Write-Log "Inserindo import './styles/fonts.css' no topo de src/main.tsx"
    $newMain = "import './styles/fonts.css';`n" + $mainContent
    $newMain | Out-File -FilePath $mainTsx -Encoding utf8
  } else {
    Write-Log "Import de fonts.css jÃ¡ presente em src/main.tsx"
  }
} else {
  Write-Log "src/main.tsx nÃ£o encontrado â€” pulando inserÃ§Ã£o de import."
}

# Run build
Write-Log "Executando build de produÃ§Ã£o..."
$pkg = Get-Content package.json -Raw | ConvertFrom-Json
if ($pkg.scripts -and $pkg.scripts.build) {
  Write-Log "Rodando: npm run build"
  npm run build
} else {
  Write-Log "Script 'build' nÃ£o encontrado em package.json â€” rodando npx vite build"
  npx vite build
}

# Check result
$distIndex = Join-Path $extractDir "dist\index.html"
if (Test-Path $distIndex) {
  Write-Host "`nSUCCESSO! Arquivo gerado:" -ForegroundColor Green
  Write-Host $distIndex
  Write-Log "VocÃª pode abrir no VS Code com: code `"$distIndex`""
} else {
  Write-Host "`nO build nÃ£o produziu dist/index.html ou houve erro." -ForegroundColor Yellow
  Write-Host "Verifique a saÃ­da do npm run build acima para erros."
}

Write-Log "Fim do script."

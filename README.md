# IPAINTV (editor)

Abre `.ipv` do ibisPaint X, edita e exporta. Feito em Zig 0.17 + SDL3.

**Sem sobrepor** (painel do Pincel): passar várias vezes em baixa opacidade
mantém o mesmo tom, sem escurecer onde os traços se cruzam.

## Rodar (fish, CachyOS)

    sudo pacman -S --needed sdl3 ffmpeg
    git clone https://github.com/eser-0112/IPAINTV-editor-de-arquivos-IPV-.git ipaintv
    cd ipaintv
    zig build run
    zig build run -- "30_Sem Título.ipv"
    zig build test

`ffmpeg` é usado pra importar vídeo/GIF, pro áudio e pra exportar WebP, GIF e MP4.

## O que tem

- Ferramentas: pincel, borracha, caneta especial, borrar, desfoque, balde
  (liso e degradê), laço, varinha, seleção retangular/elíptica, transformar,
  filtros, vetor, texto, moldura de quadrinho, conta-gotas, vista da tela.
- Seleção: o menu do topo tem também o laço à mão livre e o laço polígono.
- Cor: triângulo (claro em cima, escuro embaixo, cor pura na ponta) e barra de matiz.
- Tela nova: presets ou tamanho próprio em px, ou em cm com DPI (até 8192 px).
- Réguas: reta, radial, círculo, elipse, matriz, 1, 2 e 3 pontos de fuga,
  espelhos e caleidoscópio. Grade magnética (menu Exibir).
- Vetor: linha, retângulo, elipse, curva, linha poligonal e polígono regular.
- Texto: horizontal ou vertical, contorno (usa a 2ª cor) e fontes do sistema.
- Filtros: inclui níveis, curvas, olho de peixe, coordenadas polares, relevo,
  chrome, gota d'água e deslocamento de canais.
  Os de cor podem virar camada de ajuste (a borracha apaga o efeito).
- Balde e varinha: "Fechar vãos" impede o preenchimento de vazar por aberturas no contorno.
- Transformar: além dos cantos, há a malha de 16 pontos (não vale pra camada vetorial).
- "Renomear" no painel de camadas muda o nome da camada ou da pasta escolhida
  (Enter confirma, Esc cancela).
- Materiais prontos e textura importada (vai pra pasta `materials/`).
- Camadas com opacidade, modo de mesclagem e recorte.
- Animação: quadros, duplicar quadro, pele de cebola, fps e áudio
  (MP3, OGG, WAV, FLAC, M4A, OPUS, AAC). O áudio toca junto, é salvo no
  projeto e entra no MP4.
- Arquivos: pastas, renomear, duplicar, recortar/colar e lixeira (`_lixeira`,
  nada é apagado de verdade).
- Exportar: PNG, JPG, BMP, WebP, PSD com camadas, GIF, MP4 e `.ipv`
  (experimental).
- Arrastar pra janela: `.ipv`/`.ptv` abre, imagem vira camada, vídeo vira
  animação, áudio entra na animação aberta.

## Atalhos

Com mesa digitalizadora, a força da caneta muda o tamanho do traço e, se ligado
em "Pressão muda" (painel do Pincel), também a opacidade: de 10% a 100% do
valor escolhido. Com o mouse vale sempre o tamanho
cheio. A ponta de trás da caneta (se tiver) apaga. O timelapse do `.ipv` guarda só a espessura média de cada traço.

B pincel, E borracha, G balde, L laço, W varinha, T transformar, I conta-gotas,
X troca cores, [ ] tamanho, 0 ajusta a tela, F11 tela cheia, Espaço toca,
setas trocam de quadro, PgUp/PgDn camada, H esconde, N pele de cebola,
M desenho/animação. Ctrl+Z / Ctrl+Y, Ctrl+O arquivos, Ctrl+N novo,
Ctrl+P salva o projeto, Ctrl+S exporta PNG. Roda do mouse dá zoom, botão do
meio arrasta, botão direito apaga.

## Animação, áudio e pastas

- O canto esquerdo da fita mostra `Quadro N/total`.
- Com áudio, aparece a trilha em cima dos quadros, na mesma escala: arraste o
  meio pra deslocar e as pontas pra cortar; `-`/`+` mudam o volume. Trocar de
  quadro com a animação parada toca o trecho dele. Vale no MP4; GIF não tem som.
- Pastas: "+ Pasta com esta camada" cria uma. Subir/Descer na beirada entram ou
  saem dela. Clique no nome da pasta pra mudar a opacidade. A opacidade da pasta é aplicada camada por camada (onde as camadas
  se sobrepõem, pode diferir do ibisPaint).

## Pincéis do ibisPaint (QR)

No painel do Pincel, "Importar QR de pincel..." e escolha o print (ou solte a imagem na janela).
Todos os QRs da imagem entram em "Meus pincéis", guardados em `~/.local/share/meu_ipv_editor/pinceis`.

- Vêm do QR: nome, tamanho, opacidade, espaçamento, fluxo e ângulo.
- Não vem: o desenho da ponta nem as curvas (pressão etc.). Escolha a ponta com `<` e `>`,
  ou use "Ponta de imagem..." (PNG com fundo transparente, ou preto no branco).
- Sem pincel importado selecionado, "Pincel de imagem..." cria um pincel novo a partir da imagem.
- "Tirar" volta às pontas comuns. A imagem usa a cor atual, não as cores dela.
- Emojis do nome não aparecem (a fonte da interface não tem).

O leitor de QR é o [quirc](https://github.com/dlbeer/quirc) (licença ISC, em `third_party/quirc`).

## Limites

- Exportar para `.ipv` é **experimental**: o arquivo abre e dá pra editar no
  ibisPaint. O timelapse (experimental) refaz só os traços de tinta do pincel
  feitos desde que o desenho foi aberto: balde, borracha, formas, texto e o
  que já existia não aparecem no replay, e animação sai sem histórico.
  Também sai sem áudio; vetor e texto
  viram pixels; todos os modos de mistura do editor são gravados; camada de ajuste vai aplicada nas de baixo.
- O projeto do editor agora é `.ptv`. Os `.ipvp` antigos continuam abrindo; ao
  salvar de novo, saem como `.ptv`.
- Para converter `.ptv` em `.ipv`: abra o projeto e use Arquivos > Exportar >
  IPV do ibisPaint.
- Projetos salvos por esta versão não abrem na anterior (os antigos abrem nesta).
- O áudio começa no quadro 1 e é cortado quando a animação acaba.
- No PSD, o efeito das camadas de ajuste vai aplicado nas camadas de baixo.
- 13 pontas de pincel, sem loja.
- Vídeo: até 240 quadros, lado maior até 1280.
- Ainda não tem: recuperar histórico do ibisPaint, filtro de
  QR Code e modos de cor pra impressão (CMYK).

## Vídeo do timelapse

Arquivos > Exportar > "Vídeo do timelapse" (precisa do ffmpeg). Abra um `.ipv`
que tenha histórico, ou desenhe no editor, e sai um MP4 de 17 s. Ele revela o
desenho final na ordem dos traços e baldes; não é uma cópia do replay do
ibisPaint (erros apagados e trocas de camada não aparecem). Só pra desenho. O
histórico fica salvo dentro do `.ptv`, então dá pra fechar e continuar depois.

## Formato dos arquivos

O que já foi descoberto sobre o `.ipv` está em `docs/FORMATO.md` e sobre o QR de
pincel em `docs/PINCEIS.md` (mesmos estudos do
[IpvViewer](https://github.com/eser-0112/IpvViewer)).

## Licença

[AGPL-3.0](LICENSE). O que está em `third_party/` mantém a própria licença (stb:
MIT ou domínio público; quirc: ISC).

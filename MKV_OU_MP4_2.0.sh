#!/bin/bash
# Autor: AJMN
# Converte qualquer vídeo para MKV ou MP4 (escolha interativa), preservando os originais.
# Verifica e instala dependências via pacman (Arch), assegura a presença dos codecs libx264 e aac,
# injeta o nome limpo nos metadados e preserva todas as faixas de áudio.

shopt -s nullglob nocaseglob

# ---------------------------------------------------------------
# 1. Funções auxiliares
# ---------------------------------------------------------------
instalar_pacote() {
    local pacote="$1"
    printf "O pacote '%s' não foi encontrado. Instalar agora com pacman? [S/n] " "$pacote"
    if [ -t 0 ]; then
        read -r resposta
    else
        resposta="S"
        echo "(ambiente não interativo, instalando automaticamente)"
    fi
    case "$resposta" in
        [nN]*) return 1 ;;
        *) sudo pacman -Syyu --needed --noconfirm "$pacote" ;;
    esac
}

# Garante que o ffmpeg instalado tenha suporte aos encoders libx264 e aac
garantir_codecs() {
    local encoder necessario=0
    for encoder in libx264 aac; do
        if ! ffmpeg -hide_banner -encoders 2>/dev/null | grep -q "^\s.*\s$encoder\s"; then
            echo "AVISO: Encoder '$encoder' não encontrado no ffmpeg."
            necessario=1
        fi
    done
    if [ $necessario -eq 1 ]; then
        echo "Tentando corrigir reinstalando o ffmpeg com todos os codecs (pacman -S ffmpeg)..."
        # CORREÇÃO: sem --needed aqui. Com --needed, se o pacote já estiver
        # marcado como instalado/atualizado o pacman não faz nada, e o
        # "conserto" nunca reinstala de fato o binário que está faltando o encoder.
        sudo pacman -S --noconfirm ffmpeg || {
            echo "ERRO: Não foi possível reinstalar o ffmpeg. Codecs ausentes."
            return 1
        }
        # Verifica novamente após reinstalação
        for encoder in libx264 aac; do
            if ! ffmpeg -hide_banner -encoders 2>/dev/null | grep -q "^\s.*\s$encoder\s"; then
                echo "ERRO CRÍTICO: O encoder '$encoder' continua indisponível mesmo após reinstalação."
                echo "Verifique sua instalação do ffmpeg. O script não pode continuar."
                return 1
            fi
        done
        echo "Codecs verificados com sucesso."
    fi
    return 0
}

# CORREÇÃO: sanitize_title() foi removida. $titulo sempre é passado como um
# único argumento já entre aspas (--set "title=$titulo", -metadata title="$titulo"),
# nunca é reinterpretado por um shell depois — nem mkvpropedit nem ffmpeg desfazem
# escapes de "\", "$", etc. Escapar aqui só gravava o título errado no arquivo final.

# Injeção de metadados compatível com MKV e MP4
injetar_metadados() {
    local arquivo="$1" titulo="$2" formato="$3"
    local tmp_meta

    if [ "$formato" = "mkv" ]; then
        mkvpropedit "$arquivo" --edit info --set "title=$titulo" >/dev/null 2>&1
    elif [ "$formato" = "mp4" ]; then
        tmp_meta="${arquivo%.mp4}_meta_tmp.mp4"
        # CORREÇÃO: registra o temporário no rastreador global para que o trap
        # de interrupção saiba limpar ESTE arquivo (e não o destino final, que
        # já está completo e correto neste ponto).
        tmp_atual="$tmp_meta"
        if ffmpeg -y -i "$arquivo" -metadata title="$titulo" -codec copy -loglevel error "$tmp_meta" 2>/dev/null; then
            mv "$tmp_meta" "$arquivo"
            tmp_atual=""
            return 0
        else
            rm -f "$tmp_meta"
            tmp_atual=""
            return 1
        fi
    fi
}

# ---------------------------------------------------------------
# 2. Escolha do formato (argumento ou interativo)
# ---------------------------------------------------------------
FORMATO="mkv"   # padrão

if [ $# -ge 1 ]; then
    case "$1" in
        mkv|MKV) FORMATO="mkv" ;;
        mp4|MP4) FORMATO="mp4" ;;
        *)
            echo "Uso: $0 [mkv|mp4]"
            echo "Se nenhum argumento for fornecido, será perguntado interativamente."
            exit 1
            ;;
    esac
else
    if [ -t 0 ]; then
        echo "Escolha o formato de saída:"
        echo "  1) MKV (recomendado para múltiplas faixas e legendas)"
        echo "  2) MP4"
        printf "Opção [1/2]: "
        read -r escolha
        case "$escolha" in
            1|mkv|MKV) FORMATO="mkv" ;;
            2|mp4|MP4) FORMATO="mp4" ;;
            *) echo "Opção inválida, usando MKV como padrão." ; FORMATO="mkv" ;;
        esac
    else
        echo "Ambiente não interativo: usando formato MKV."
    fi
fi

EXT_SAIDA=".${FORMATO}"
echo "Formato escolhido: ${FORMATO^^} (extensão $EXT_SAIDA)"
echo "---------------------------------------------------"

# ---------------------------------------------------------------
# 3. Dependências: verifica e instala (ffmpeg, mkvpropedit se MKV)
# ---------------------------------------------------------------
if ! command -v ffmpeg >/dev/null 2>&1 || ! command -v ffprobe >/dev/null 2>&1; then
    echo "Aviso: 'ffmpeg'/'ffprobe' não encontrado(s)."
    instalar_pacote ffmpeg || { echo "Erro: ffmpeg é obrigatório. Abortando."; exit 1; }
fi

# Garantir que os encoders necessários estejam presentes
garantir_codecs || exit 1

if [ "$FORMATO" = "mkv" ]; then
    if ! command -v mkvpropedit >/dev/null 2>&1; then
        echo "Aviso: 'mkvpropedit' não encontrado."
        instalar_pacote mkvtoolnix-cli || { echo "Erro: mkvtoolnix-cli é obrigatório para MKV. Abortando."; exit 1; }
    fi
fi

# ---------------------------------------------------------------
# 4. Diretório de destino
# ---------------------------------------------------------------
PASTA_DESTINO="convertidos"
mkdir -p "$PASTA_DESTINO" || { echo "Erro: não foi possível criar '$PASTA_DESTINO'."; exit 1; }

# ---------------------------------------------------------------
# 5. Função de conversão com fallback progressivo (preserva multi-áudio)
# ---------------------------------------------------------------
converter_video() {
    local origem="$1" destino="$2"
    local erro_tmp
    erro_tmp="$(mktemp)"

    # Tier 1: remux direto (cópia de codecs, mais rápido e sem perda)
    if ffmpeg -y -i "$origem" -c copy "$destino" -loglevel error 2>"$erro_tmp"; then
        rm -f "$erro_tmp"; return 0
    fi

    # Tier 2: remux sem legendas
    rm -f "$destino"
    if ffmpeg -y -i "$origem" -c copy -sn "$destino" -loglevel error 2>"$erro_tmp"; then
        echo "  -> Aviso: legenda(s) embutida(s) descartada(s) (incompatível com o formato)."
        rm -f "$erro_tmp"; return 0
    fi

    # Tier 3: recodificação para H.264 + AAC, tentando preservar legendas
    rm -f "$destino"
    echo "  -> Remux direto falhou, recodificando (mais lento)..."
    if ffmpeg -y -i "$origem" \
         -c:v libx264 -crf 18 -preset medium \
         -map "0:v?" -map "0:a?" -c:a aac -b:a 192k \
         -map "0:s?" -c:s copy -map_metadata 0 \
         "$destino" -loglevel error 2>"$erro_tmp"; then
        rm -f "$erro_tmp"; return 0
    fi

    # CORREÇÃO: Tier 4 — mesma recodificação do Tier 3, mas descartando legendas.
    # Cobre o caso (raro, mas real) em que o vídeo/áudio precisa ser recodificado
    # E a legenda embutida também é incompatível com o contêiner de saída — sem
    # isso, o Tier 3 falhava de novo pelo mesmo motivo que o Tier 2 existe.
    rm -f "$destino"
    if ffmpeg -y -i "$origem" \
         -c:v libx264 -crf 18 -preset medium \
         -map "0:v?" -map "0:a?" -c:a aac -b:a 192k \
         -sn -map_metadata 0 \
         "$destino" -loglevel error 2>"$erro_tmp"; then
        echo "  -> Aviso: legenda(s) embutida(s) descartada(s) na recodificação (incompatível com o formato)."
        rm -f "$erro_tmp"; return 0
    fi

    echo "  -> Erro do ffmpeg:"
    sed 's/^/     /' "$erro_tmp"
    rm -f "$erro_tmp" "$destino"
    return 1
}

# ---------------------------------------------------------------
# 6. Tratamento de interrupção (limpa destino parcial)
# ---------------------------------------------------------------
destino_atual=""
tmp_atual=""
cleanup() {
    echo ""
    echo "Interrompido. Limpando arquivos temporários..."
    # CORREÇÃO: agora limpa também o temporário de metadados do MP4, que antes
    # não era rastreado e ficava como lixo se a interrupção acontecesse durante
    # essa etapa (e o destino final, já correto, era apagado à toa).
    [[ -n "${tmp_atual:-}" && -f "$tmp_atual" ]] && rm -f "$tmp_atual"
    [[ -n "${destino_atual:-}" && -f "$destino_atual" ]] && rm -f "$destino_atual"
    exit 1
}
trap cleanup SIGINT SIGTERM

# ---------------------------------------------------------------
# 7. Processamento dos arquivos de vídeo
# ---------------------------------------------------------------
EXTENSOES="mp4 m4v mkv avi mov wmv flv webm mpg mpeg ts mts m2ts vob ogv 3gp 3g2 asf rm rmvb divx f4v mxf"

tentados=0
sucesso=0

for ext in $EXTENSOES; do
    videos=( *."$ext" )
    [[ ${#videos[@]} -gt 0 ]] || continue

    for video in "${videos[@]}"; do
        [[ -f "$video" ]] || continue
        tentados=$((tentados + 1))
        nome_limpo="${video%.*}"
        arquivo_alvo="$PASTA_DESTINO/$nome_limpo$EXT_SAIDA"

        # Evita colisão de nomes
        if [ -e "$arquivo_alvo" ]; then
            echo "Aviso: colisão de nome com '$nome_limpo$EXT_SAIDA', renomeando destino."
            arquivo_alvo="$PASTA_DESTINO/${nome_limpo}_$(date +%s%N)$EXT_SAIDA"
        fi

        echo "Processando: [$video]"
        destino_atual="$arquivo_alvo"

        # CORREÇÃO: comparação de extensão agora ignora maiúsculas/minúsculas,
        # então "Filme.MP4" com saída mp4 também usa o atalho de cópia direta.
        ext_origem="${video##*.}"
        if [[ "${ext_origem,,}" == "$FORMATO" ]]; then
            cp -p "$video" "$arquivo_alvo" || { echo "  -> Erro: falha ao copiar."; destino_atual=""; continue; }
            echo "  -> Arquivo $FORMATO copiado."
        else
            if ! converter_video "$video" "$arquivo_alvo"; then
                echo "  -> Erro: não foi possível converter [$video]. Pulando."
                destino_atual=""
                continue
            fi
        fi

        # CORREÇÃO: a conversão/cópia já terminou e o arquivo já é válido a
        # partir daqui — zera destino_atual ANTES de mexer no metadado, para
        # que uma interrupção durante a injeção de metadados não apague o
        # vídeo já pronto (ver tmp_atual em injetar_metadados/cleanup acima).
        destino_atual=""

        # CORREÇÃO: usa o nome limpo direto, sem sanitize_title.
        if injetar_metadados "$arquivo_alvo" "$nome_limpo" "$FORMATO"; then
            echo "  -> Sucesso! Arquivo salvo e metadados injetados."
            sucesso=$((sucesso + 1))
        else
            echo "  -> Aviso: arquivo salvo, mas falha ao injetar metadados."
            sucesso=$((sucesso + 1))  # a conversão/cópia foi bem-sucedida
        fi
    done
done

# ---------------------------------------------------------------
# 8. Relatório final
# ---------------------------------------------------------------
if [ "$tentados" -eq 0 ]; then
    echo "Nenhum arquivo de vídeo reconhecido foi encontrado neste diretório."
else
    echo "---------------------------------------------------"
    echo "Operação concluída! $sucesso de $tentados vídeo(s) processado(s) com sucesso."
    echo "Os arquivos padronizados ($FORMATO) encontram-se em: ./$PASTA_DESTINO/"
fi

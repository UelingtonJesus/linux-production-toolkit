#!/bin/bash
# =============================================================================
# mq_queue_depth_analysis.sh
# Conecta via SSH em um servidor IBM MQ e analisa alertas de PROFUNDIDADE DE
# FILA (ex: "qm-prdsigitm-queue-SIGITM.SAGRE.RESPOSTA - Profundidade da fila: 501").
# Identifica a causa provável (sem consumidor, consumidor travado/lento,
# produção maior que consumo, canal parado, transação pendente, GET inibido,
# fila cheia) e QUEM está conectado (consumidores/produtores, usuário, PID,
# IP de origem), para direcionar a tratativa ao time correto.
#
# Uso:
#   ./mq_queue_depth_analysis.sh        (sem parâmetros: modo interativo)
#   ./mq_queue_depth_analysis.sh -H <host|ip> -u <user> -q <alerta|fila> [-Q <qmgr>] [-p <senha>] [-P 22] [-i 10] [-n 10] [-o relatorio.txt]
#
#   -H  host ou IP                                   (obrigatório)
#   -u  usuário SSH                                  (obrigatório)
#   -q  nome do alerta OU da fila. Aceita o texto do alerta como
#       "qm-prdsigitm-queue-SIGITM.SAGRE.RESPOSTA" (extrai QMgr e fila) ou só
#       "SIGITM.SAGRE.RESPOSTA"
#   -Q  queue manager (opcional; se omitido é detectado pelo alerta/dspmq)
#   -p  senha (se omitida, será solicitada sem eco; também lê env SSH_PASS)
#   -P  porta SSH (padrão 22)
#   -i  intervalo da 2ª amostra para medir se a fila cresce/drena (padrão 10s)
#   -n  linhas das listas (padrão 10)
#   -o  salva também o relatório em arquivo
#
# Somente leitura (apenas DISPLAY/dspmq; nada é alterado, nenhuma mensagem é
# lida ou removida). Não exige root, mas o 'runmqsc' exige que o usuário
# esteja no grupo 'mqm'. Sem isso o script avisa e entrega o que for possível
# (processos, canais ativos, logs legíveis) e indica o time de MQ a acionar.
# =============================================================================

HOST=""; USR=""; PASS="${SSH_PASS:-}"; PORT=22; INT=10; TOPN=10; OUT=""; TARGET=""; QMHINT=""

usage() { awk 'NR>1 && /^#/{sub(/^# ?/,""); print} NR>1 && !/^#/{exit}' "$0"; exit 1; }

while getopts "H:u:p:P:q:Q:i:n:o:h" o; do
  case $o in
    H) HOST=$OPTARG ;; u) USR=$OPTARG ;; p) PASS=$OPTARG ;; P) PORT=$OPTARG ;;
    q) TARGET=$OPTARG ;; Q) QMHINT=$OPTARG ;; i) INT=$OPTARG ;; n) TOPN=$OPTARG ;;
    o) OUT=$OPTARG ;; *) usage ;;
  esac
done

INTERATIVO=0
if [ -z "$HOST" ] || [ -z "$USR" ] || [ -z "$TARGET" ]; then
  INTERATIVO=1
  echo "=== Análise de profundidade de fila IBM MQ ===" >&2
fi
while [ -z "$HOST" ];   do read -rp "Host ou IP: " HOST; done
while [ -z "$USR" ];    do read -rp "Usuário SSH: " USR; done
if [ -z "$PASS" ]; then
  while [ -z "$PASS" ]; do read -rsp "Senha de $USR@$HOST: " PASS; echo >&2; done
fi
while [ -z "$TARGET" ]; do read -rp "Nome da fila: " TARGET; done
if [ "$INTERATIVO" = 1 ]; then
  if [ -z "$QMHINT" ]; then read -rp "Queue manager [Enter = detectar automaticamente]: " QMHINT; fi
  read -rp "Porta SSH [$PORT]: " P_IN; PORT=${P_IN:-$PORT}
  read -rp "Intervalo da 2ª amostra em segundos [$INT]: " I_IN; INT=${I_IN:-$INT}
  echo "Conectando em $USR@$HOST:$PORT ..." >&2
fi
case "$INT"  in ''|*[!0-9]*) INT=10 ;; esac
case "$TOPN" in ''|*[!0-9]*) TOPN=10 ;; esac
[ "$INT" -lt 1 ] && INT=1

# Extrai QMgr e fila do texto do alerta: qm-<qmgr>-queue-<FILA>
QUEUE="$TARGET"
shopt -s nocasematch
if [[ "$TARGET" =~ ^(qm[-_])?(.+)-queue-(.+)$ ]]; then
  [ -z "$QMHINT" ] && QMHINT="${BASH_REMATCH[2]}"
  QUEUE="${BASH_REMATCH[3]}"
fi
shopt -u nocasematch
QUEUE=$(printf '%s' "$QUEUE" | tr -d "[:space:]'\"")
QMHINT=$(printf '%s' "$QMHINT" | tr -d "[:space:]'\"")
echo "Fila: $QUEUE | QMgr (dica): ${QMHINT:-auto}" >&2

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o LogLevel=ERROR -o ConnectTimeout=15 -p "$PORT")

# --- Script remoto (executado via stdin do ssh) ------------------------------
read -r -d '' REMOTE <<'EOF'
QMHINT="$1"; QUEUE="$2"; INT="${3:-10}"; TOPN="${4:-10}"
export LC_ALL=C
ME=$(id -un); SUMMARY=""; DX=""; NOACCESS=0

hr()  { printf '\n%s\n %s\n%s\n' "================================================================" "$1" "================================================================"; }
flag() { local t; case "$1" in 0) t="[  OK   ]" ;; 1) t="[ATENCAO]" ;; *) t="[CRITICO]" ;; esac; SUMMARY="${SUMMARY}${t} $2
"; }
dx() { DX="${DX}  - $1
"; }
lvl() { awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN{print (v+0>=c)?2:((v+0>=w)?1:0)}'; }
norm() { printf '%s' "$1" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9'; }
fdur() { awk -v s="$1" 'BEGIN{ if(s<0)s=0; d=int(s/86400); h=int(s%86400/3600); m=int(s%3600/60); x=s%60;
         if(d>0)printf "%dd %dh %dm",d,h,m; else if(h>0)printf "%dh %dm %ds",h,m,x; else if(m>0)printf "%dm %ds",m,x; else printf "%ds",s }'; }
age_since() { # data hora(HH.MM.SS) -> segundos desde então
  [ -z "$1" ] && return
  local e; e=$(date -d "$1 $(printf '%s' "$2" | tr . :)" +%s 2>/dev/null) || return
  echo $(( $(date +%s) - e ))
}

team_for_user() {
  case "$1" in
    root|bin|daemon|sys|adm)        echo "SO/Unix" ;;
    mqm)                            echo "Middleware / Administração IBM MQ" ;;
    oracle|grid|ora*|postgres|mysql|db2*) echo "DBA / Banco de Dados" ;;
    weblogic|wls*|jboss|wildfly|tomcat|was|wasadmin|activemq|kafka|rabbitmq) echo "Middleware" ;;
    nagios|monitoracao|zabbix)      echo "Monitoração" ;;
    "$ME")                          echo "Time do usuário atual ($ME) - dono da aplicação" ;;
    *)                              echo "Owner '$1' (identificar time responsável pela aplicação)" ;;
  esac
}

# runmqsc output -> um registro por linha
recs() {
  sed -r 's/^AMQ[0-9]+I: Display .*/@@REC/' | awk '
    /^@@REC$/ {if(l!="")print l; l=""; next}
    /^AMQ[0-9]+[IEW]:/ {next}
    /^(Starting MQSC|One MQSC|No commands|All valid|[0-9]+ MQSC|[0-9]+ command)/ {next}
    /^[ \t]*[0-9]+ : / {next}
    /Copyright/ {next}
    /^[ \t]*$/ {next}
    {gsub(/^[ \t]+/,""); l=l" "$0}
    END{if(l!="")print l}'
}
# valor de um atributo NOME(valor) lido do stdin
ga() { grep -o -E "(^|[[:space:]])$1\([^)]*\)" | head -1 | sed -r 's/^[[:space:]]*[A-Za-z0-9_]+\(//; s/\)$//; s/^ +//; s/ +$//'; }

MQRUN=""   # prefixo opcional (sudo -n -u mqm) quando o usuário logado não tem acesso
fixc() { case "$1" in *\(*) case "$1" in *\)*) printf '%s' "$1" ;; *) printf '%s)' "$1" ;; esac ;; *) printf '%s' "$1" ;; esac; }
mqsc() { printf '%s\n' "$1" | $MQRUN ${MQBIN:+$MQBIN/}runmqsc "$QM" 2>&1; }

# ============================ 1. AMBIENTE MQ =================================
hr "1. HOST E AMBIENTE IBM MQ"
echo "Host.....: $(hostname -f 2>/dev/null || hostname)"
echo "Data.....: $(date '+%F %T %Z') | Executando como: $ME (grupos: $(id -Gn | tr ' ' ','))"
id -Gn | tr ' ' '\n' | grep -qx mqm && echo "Grupo mqm: SIM" || echo "Grupo mqm: NÃO (o acesso ao runmqsc pode vir de setmqaut/sudo; é testado abaixo)"

MQBIN=""
for d in /opt/mqm/bin /usr/mqm/bin $(ls -d /opt/mqm*/bin /opt/ibm/mq*/bin 2>/dev/null); do
  [ -x "$d/dspmq" ] && { MQBIN="$d"; break; }
done
[ -z "$MQBIN" ] && command -v dspmq >/dev/null 2>&1 && MQBIN=$(dirname "$(command -v dspmq)")
if [ -z "$MQBIN" ]; then
  echo "IBM MQ não encontrado para este usuário (dspmq ausente). Procurando processos MQ..."
else
  export PATH="$MQBIN:$PATH"
  echo "MQ bin...: $MQBIN"
  echo "Versão...: IBM MQ $(dspmqver -f 2 2>/dev/null | head -1 | sed 's/^ *Version: *//')"
fi

echo; echo "--- Queue managers ---"
QMLIST=$( [ -n "$MQBIN" ] && dspmq 2>&1 )
echo "${QMLIST:-n/d}"
QM=""
if [ -n "$QMLIST" ]; then
  NAMES=$(printf '%s\n' "$QMLIST" | grep -o 'QMNAME([^)]*)' | sed 's/QMNAME(//;s/)$//')
  if [ -n "$QMHINT" ]; then
    QM=$(printf '%s\n' "$NAMES" | grep -x -- "$QMHINT" | head -1)
    [ -z "$QM" ] && for n in $NAMES; do [ "$(norm "$n")" = "$(norm "$QMHINT")" ] && { QM=$n; break; }; done
    [ -z "$QM" ] && for n in $NAMES; do case "$(norm "$n")" in *"$(norm "$QMHINT")"*) QM=$n; break ;; esac; done
  fi
  if [ -z "$QM" ]; then
    NQ=$(printf '%s\n' "$NAMES" | grep -c .)
    if [ "$NQ" -eq 1 ]; then QM=$NAMES; else
      # sem dica: procura a fila em cada queue manager em execução
      RUNNING=$(printf '%s\n' "$QMLIST" | grep 'STATUS(Running' | grep -o 'QMNAME([^)]*)' | sed 's/QMNAME(//;s/)$//')
      UQ0=$(printf '%s' "$QUEUE" | tr 'a-z' 'A-Z'); MATCHES=""
      for n in $RUNNING; do
        r=$(printf "DISPLAY QUEUE('%s') ALL\n" "$UQ0" | runmqsc "$n" 2>&1)
        printf '%s' "$r" | grep -q 'AMQ8409I' && MATCHES="$MATCHES $n"
      done
      QM=$(echo $MATCHES | awk '{print $1}')
      if [ -n "$QM" ]; then
        echo "Fila '$UQ0' localizada no queue manager: $QM"
        [ "$(echo $MATCHES | wc -w)" -gt 1 ] && echo "AVISO: a fila existe em mais de um queue manager ($MATCHES); usando $QM. Informe -Q para escolher."
      else
        QM=$(echo $RUNNING | awk '{print $1}')
        echo "AVISO: fila não localizada nos queue managers em execução (ou sem acesso ao runmqsc); usando '$QM'. Informe com -Q."
      fi
    fi
  fi
fi
echo; echo ">>> Queue manager analisado: ${QM:-(nenhum)}   |   Fila: $QUEUE"

QMSTATE=$(printf '%s\n' "$QMLIST" | grep -F "QMNAME($QM)" | grep -o 'STATUS([^)]*)' | head -1 | sed 's/STATUS(//;s/)$//')
if [ -n "$QM" ]; then
  case "$QMSTATE" in Running*|"Running") flag 0 "Queue manager $QM: $QMSTATE" ;; *) flag 2 "Queue manager $QM: ${QMSTATE:-estado desconhecido}"; dx "Queue manager fora do ar/instável ($QMSTATE): acionar Middleware/MQ imediatamente." ;; esac
fi

echo; echo "--- Processos MQ do queue manager ---"
ps -eo user=,pid=,etime=,args= 2>/dev/null | grep -E 'amq[a-z0-9]+|runmq[a-z]+' | grep -v 'grep\|bash' | grep -i -- "${QM:-.}" | awk '{u=$1; p=$4; sub(/^.*\//,"",p); c[u" "p]++} END{for(k in c) printf "  %-10s x%d\n",k,c[k]}' | sort | head -20
LSN=$(ps -eo args= 2>/dev/null | grep -E 'runmqlsr' | grep -v grep | grep -i -- "${QM:-.}" | head -3)
if [ -n "$LSN" ]; then echo "Listener(s):"; echo "$LSN" | sed 's/^/  /'; else echo "Listener: nenhum processo runmqlsr encontrado (pode ser gerido por serviço do QM)."; fi

# ============================ 2. ACESSO runmqsc ==============================
if [ -n "$QM" ] && command -v runmqsc >/dev/null 2>&1; then
  [ -x "$MQBIN/setmqenv" ] && . "$MQBIN/setmqenv" -m "$QM" >/dev/null 2>&1
  T=$(mqsc "DISPLAY QMGR QMNAME")
  if ! printf '%s' "$T" | grep -q 'AMQ8408I'; then
    NOACCESS=1
    # tenta como usuário mqm via sudo sem senha (se liberado para este usuário)
    if [ "$ME" != mqm ] && sudo -n -u mqm true >/dev/null 2>&1; then
      MQRUN="sudo -n -u mqm"; T=$(mqsc "DISPLAY QMGR QMNAME")
      printf '%s' "$T" | grep -q 'AMQ8408I' && { NOACCESS=0; echo "INFO: acesso ao runmqsc obtido via 'sudo -n -u mqm'."; } || MQRUN=""
    fi
  fi
else NOACCESS=1; T="runmqsc/QM indisponível"; fi

if [ "$NOACCESS" = 1 ]; then
  hr "ACESSO NEGADO AO runmqsc"
  echo "O usuário '$ME' não consegue consultar o queue manager via runmqsc."
  echo "Resposta: $(printf '%s' "$T" | head -3 | cut -c1-200)"
  echo "Normalmente é preciso pertencer ao grupo 'mqm' (ou ter autoridade +dsp via setmqaut)."
  echo "Alternativa: rodar o script com o usuário mqm (-u mqm) nos servidores em que ele estiver disponível."
  flag 1 "Sem acesso ao runmqsc: profundidade/consumidores não puderam ser consultados"
  dx "Sem acesso ao runmqsc: acionar o administrador MQ ($(team_for_user mqm)) para rodar: DISPLAY QSTATUS('$QUEUE') TYPE(QUEUE) ALL e TYPE(HANDLE) ALL."
fi

if [ "$NOACCESS" = 0 ]; then
echo; echo "Acesso ao runmqsc: OK (como '$ME'${MQRUN:+ via sudo mqm})"
# ============================ 3. DEFINIÇÃO DA FILA ===========================
hr "2. FILA $QUEUE"
QDEF=$(mqsc "DISPLAY QUEUE('$QUEUE') ALL")
if printf '%s' "$QDEF" | grep -q 'AMQ8147E'; then
  UQ=$(printf '%s' "$QUEUE" | tr 'a-z' 'A-Z')
  [ "$UQ" != "$QUEUE" ] && QDEF=$(mqsc "DISPLAY QUEUE('$UQ') ALL") && QUEUE=$UQ
fi
if printf '%s' "$QDEF" | grep -q 'AMQ8147E'; then
  echo "Fila '$QUEUE' NÃO existe no queue manager $QM. Filas parecidas:"
  mqsc "DISPLAY QUEUE('*$(printf '%s' "$QUEUE" | awk -F. '{print $NF}')*')" | recs | grep -o 'QUEUE([^)]*)' | head -10 | sed 's/^/  /'
  flag 2 "Fila $QUEUE não encontrada em $QM"
else
  QL=$(printf '%s\n' "$QDEF" | recs | head -1)
  QTYPE=$(printf '%s' "$QL" | ga TYPE)
  echo "Tipo.....: $QTYPE  | USAGE: $(printf '%s' "$QL" | ga USAGE) | DEFPSIST: $(printf '%s' "$QL" | ga DEFPSIST) | CLUSTER: $(printf '%s' "$QL" | ga CLUSTER)"
  # alias/remota -> resolve para a fila física
  case "$QTYPE" in
    QALIAS)  TGT=$(printf '%s' "$QL" | ga TARGET); echo "ALIAS para: $TGT -> analisando a fila destino"; QUEUE=$TGT
             QL=$(mqsc "DISPLAY QUEUE('$QUEUE') ALL" | recs | head -1); QTYPE=$(printf '%s' "$QL" | ga TYPE) ;;
    QREMOTE) echo "Fila REMOTA -> RNAME=$(printf '%s' "$QL" | ga RNAME) RQMNAME=$(printf '%s' "$QL" | ga RQMNAME) XMITQ=$(printf '%s' "$QL" | ga XMITQ)"
             XQ=$(printf '%s' "$QL" | ga XMITQ); [ -n "$XQ" ] && { QUEUE=$XQ; QL=$(mqsc "DISPLAY QUEUE('$QUEUE') ALL" | recs | head -1); QTYPE=$(printf '%s' "$QL" | ga TYPE); echo "Analisando a fila de transmissão $QUEUE"; } ;;
  esac
  USAGE=$(printf '%s' "$QL" | ga USAGE)
  MAXD=$(printf '%s' "$QL" | ga MAXDEPTH); DEPTH=$(printf '%s' "$QL" | ga CURDEPTH)
  GETS=$(printf '%s' "$QL" | ga GET); PUTS=$(printf '%s' "$QL" | ga PUT)
  HI=$(printf '%s' "$QL" | ga QDEPTHHI); LO=$(printf '%s' "$QL" | ga QDEPTHLO)
  echo "MAXDEPTH.: $MAXD | QDEPTHHI: ${HI}% | QDEPTHLO: ${LO}% | MAXMSGL: $(printf '%s' "$QL" | ga MAXMSGL)"
  echo "GET......: $GETS | PUT: $PUTS | SHARE: $(printf '%s' "$QL" | ga SHARE) | DEFSOPT: $(printf '%s' "$QL" | ga DEFSOPT)"
  echo "TRIGGER..: $(printf '%s' "$QL" | ga TRIGGER) (TRIGTYPE $(printf '%s' "$QL" | ga TRIGTYPE), INITQ '$(printf '%s' "$QL" | ga INITQ)', PROCESS '$(printf '%s' "$QL" | ga PROCESS)')"
  echo "Backout..: BOQNAME '$(printf '%s' "$QL" | ga BOQNAME)' BOTHRESH $(printf '%s' "$QL" | ga BOTHRESH)"
  echo "Alterada.: $(printf '%s' "$QL" | ga ALTDATE) $(printf '%s' "$QL" | ga ALTTIME)"

  # ============================ 4. STATUS E CRESCIMENTO =======================
  hr "3. STATUS DA FILA (profundidade, consumidores, idade)"
  S1=$(mqsc "DISPLAY QSTATUS('$QUEUE') TYPE(QUEUE) ALL" | recs | head -1)
  DEPTH=$(printf '%s' "$S1" | ga CURDEPTH); IP=$(printf '%s' "$S1" | ga IPPROCS); OP=$(printf '%s' "$S1" | ga OPPROCS)
  UNC=$(printf '%s' "$S1" | ga UNCOM); MAGE=$(printf '%s' "$S1" | ga MSGAGE); QT=$(printf '%s' "$S1" | ga QTIME)
  LGD=$(printf '%s' "$S1" | ga LGETDATE); LGT=$(printf '%s' "$S1" | ga LGETTIME)
  LPD=$(printf '%s' "$S1" | ga LPUTDATE); LPT=$(printf '%s' "$S1" | ga LPUTTIME)
  DEPTH=${DEPTH:-0}; IP=${IP:-0}; OP=${OP:-0}; MAXD=${MAXD:-0}
  PCT=0; [ "$MAXD" -gt 0 ] 2>/dev/null && PCT=$((DEPTH*100/MAXD))
  GAGE=$(age_since "$LGD" "$LGT"); PAGE=$(age_since "$LPD" "$LPT")
  echo "Profundidade atual.: $DEPTH de $MAXD (${PCT}%)"
  echo "Consumidores (IPPROCS, abertos p/ leitura) : $IP"
  echo "Produtores   (OPPROCS, abertos p/ gravação): $OP"
  echo "Msgs não commitadas (UNCOM): ${UNC:-?}"
  echo "Idade da msg mais antiga (MSGAGE): $( [ -n "$MAGE" ] && fdur "$MAGE" || echo n/d )"
  echo "Tempo médio na fila (QTIME curto/longo, µs): ${QT:-n/d}"
  MONQ=$(printf '%s' "$QL" | ga MONQ)
  if [ -n "$LGD" ]; then echo "Último GET: $LGD $LGT  ${GAGE:+(há $(fdur "$GAGE"))}"; else echo "Último GET: n/d (nenhum GET registrado desde o início do QMgr ou monitoramento desligado; MONQ=${MONQ:-?})"; fi
  if [ -n "$LPD" ]; then echo "Último PUT: $LPD $LPT  ${PAGE:+(há $(fdur "$PAGE"))}"; else echo "Último PUT: n/d (nenhum PUT registrado desde o início do QMgr ou monitoramento desligado; MONQ=${MONQ:-?})"; fi

  echo; echo "Coletando 2ª amostra em ${INT}s para medir tendência..."
  sleep "$INT"
  S2=$(mqsc "DISPLAY QSTATUS('$QUEUE') TYPE(QUEUE) ALL" | recs | head -1)
  D2=$(printf '%s' "$S2" | ga CURDEPTH); D2=${D2:-$DEPTH}
  LGT2=$(printf '%s' "$S2" | ga LGETTIME); LGD2=$(printf '%s' "$S2" | ga LGETDATE)
  LPT2=$(printf '%s' "$S2" | ga LPUTTIME); LPD2=$(printf '%s' "$S2" | ga LPUTDATE)
  DELTA=$((D2-DEPTH)); RATE=$(awk -v d="$DELTA" -v i="$INT" 'BEGIN{printf "%.1f", d*60/i}')
  GETMOVED=0; [ "$LGT2$LGD2" != "$LGT$LGD" ] && GETMOVED=1
  PUTMOVED=0; [ "$LPT2$LPD2" != "$LPT$LPD" ] && PUTMOVED=1
  if   [ "$DELTA" -gt 0 ]; then TREND="CRESCENDO (+$DELTA msgs em ${INT}s = ${RATE} msgs/min)"
  elif [ "$DELTA" -lt 0 ]; then TREND="DRENANDO ($DELTA msgs em ${INT}s = ${RATE} msgs/min)"
  else TREND="ESTÁVEL (sem variação em ${INT}s)"; fi
  echo "Tendência: $TREND | profundidade agora: $D2"
  echo "Houve GET na janela: $( [ $GETMOVED = 1 ] && echo SIM || echo NÃO ) | Houve PUT na janela: $( [ $PUTMOVED = 1 ] && echo SIM || echo NÃO )"
  if [ "$DELTA" -lt 0 ]; then
    ETA=$(awk -v d="$D2" -v r="$DELTA" -v i="$INT" 'BEGIN{ if(r<0){printf "%d", d/(-r/i)} }'); [ -n "$ETA" ] && echo "Estimativa para zerar no ritmo atual: $(fdur "$ETA")"
  fi

  flag "$(lvl "$PCT" 50 80)" "Fila $QUEUE: profundidade $D2/$MAXD (${PCT}%) - $TREND"

  # ============================ 5. QUEM ESTÁ CONECTADO ========================
  hr "4. QUEM ESTÁ CONECTADO NA FILA (consumidores e produtores)"
  CH=$(mqsc "DISPLAY CHSTATUS(*) ALL" | recs)
  H=$(mqsc "DISPLAY QSTATUS('$QUEUE') TYPE(HANDLE) ALL" | recs)
  if [ -z "$H" ]; then echo "Nenhum handle aberto: NENHUMA aplicação está com a fila aberta agora."
  else
    printf "%-20s %-22s %-12s %-9s %-24s %-30s %-12s %s\n" PAPEL APLICACAO USUARIO PID CANAL ORIGEM QM_REMOTO ESTADO
    printf '%s\n' "$H" | while IFS= read -r l; do
      inp=$(printf '%s' "$l" | ga INPUT); out=$(printf '%s' "$l" | ga OUTPUT); brw=$(printf '%s' "$l" | ga BROWSE)
      role=""; case "$inp" in SHARED|EXCL) role="CONSUMIDOR" ;; esac
      [ "$out" = YES ] && role="${role:+$role+}PRODUTOR"
      [ "$brw" = YES ] && role="${role:+$role+}BROWSE"
      [ -z "$role" ] && role="(aberta)"
      conn=$(fixc "$(printf '%s' "$l" | ga CONNAME)"); ipo=${conn%%(*}; ch=$(printf '%s' "$l" | ga CHANNEL)
      rq=""; [ -n "$ch" ] && rq=$(printf '%s\n' "$CH" | grep -F "CHANNEL($ch)" | grep -F -- "${ipo:-@@}" | head -1 | ga RQMNAME)
      printf "%s|%s|%s|%s|%s|%s|%s|%s\n" "$role" "$(printf '%s' "$l" | ga APPLTAG)" "$(printf '%s' "$l" | ga USERID)" "$(printf '%s' "$l" | ga PID)" "$ch" "${ipo:-local}" "${rq:--}" "$(printf '%s' "$l" | ga ASTATE)"
    done | sort | uniq -c | sort -rn | head -n "$((TOPN*2))" | while IFS='|' read -r a b c d e f g h; do
      cnt=$(echo "$a" | awk '{print $1}'); role=$(echo "$a" | sed -r 's/^ *[0-9]+ //')
      host=""; case "$f" in local|"") ;; *) host=$(getent hosts "$f" 2>/dev/null | awk '{print $2}' | head -1) ;; esac
      printf "%-20s %-22s %-12s %-9s %-24s %-30s %-12s %s (x%s)\n" "$role" "${b:0:22}" "${c:-.}" "${d:-.}" "${e:0:24}" "${f}${host:+ ($host)}" "$g" "${h:-.}" "$cnt"
    done
    echo "(APLICACAO amqrmppa/runmqchl = agente de canal MQ: a origem é outro queue manager, indicado em QM_REMOTO; o produtor real está lá.)"
    echo
    echo "Processos LOCAIS (PIDs acima, conexão bindings) neste servidor:"
    printf '%s\n' "$H" | while IFS= read -r l; do [ -z "$(printf '%s' "$l" | ga CHANNEL)" ] && printf '%s\n' "$(printf '%s' "$l" | ga PID)"; done | sort -u | grep -E '^[0-9]+$' | head -10 | while read -r p; do
      ps -o user=,etime=,args= -p "$p" 2>/dev/null | cut -c1-170 | sed "s/^/  pid $p: /"
    done
    echo "(Conexões por CANAL são clientes remotos: o IP de ORIGEM mostra qual servidor/aplicação está ligada.)"
  fi

  # ============================ 6. CANAIS =====================================
  hr "5. CANAIS"
  if [ "$USAGE" = XMITQ ]; then
    echo "Esta é uma FILA DE TRANSMISSÃO: mensagens acumulam quando o canal sender não envia."
    DEFS=$(mqsc "DISPLAY CHANNEL(*) WHERE(XMITQ EQ '$QUEUE')" | recs | grep -o 'CHANNEL([^)]*)' | sed 's/CHANNEL(//;s/)$//')
    echo "Canais que usam $QUEUE: ${DEFS:-nenhum encontrado (cluster/default?)}"
    for c in $DEFS; do
      st=$(printf '%s\n' "$CH" | grep -F "CHANNEL($c)" | grep -v 'CHLTYPE(SVRCONN)' | head -1 | ga STATUS)
      echo "  $c -> ${st:-INATIVO (sem status = canal parado/nunca iniciou)}"
      case "$st" in RUNNING) ;; *) flag 2 "Canal $c da fila de transmissão $QUEUE: ${st:-INATIVO}"; dx "Canal $c ($QUEUE é XMITQ) está ${st:-INATIVO}: iniciar/diagnosticar o canal (START CHANNEL / logs AMQERR) e checar rede/QM remoto." ;; esac
    done
  fi
  echo; echo "--- Canais com status (não-SVRCONN) ---"
  printf "%-26s %-8s %-12s %-24s %-9s %s\n" CANAL TIPO STATUS CONEXAO MSGS ULTIMA_MSG
  printf '%s\n' "$CH" | grep -v 'CHLTYPE(SVRCONN)' | while IFS= read -r l; do
    printf "%-26s %-8s %-12s %-24s %-9s %s %s\n" "$(printf '%s' "$l" | ga CHANNEL)" "$(printf '%s' "$l" | ga CHLTYPE)" "$(printf '%s' "$l" | ga STATUS)" "$(fixc "$(printf '%s' "$l" | ga CONNAME)" | cut -c1-24)" "$(printf '%s' "$l" | ga MSGS)" "$(printf '%s' "$l" | ga LSTMSGDA)" "$(printf '%s' "$l" | ga LSTMSGTI)"
  done | head -n "$((TOPN+5))"
  BADCH=$(printf '%s\n' "$CH" | grep -v 'CHLTYPE(SVRCONN)' | grep -E 'STATUS\((RETRYING|STOPPED|BINDING|PAUSED|STOPPING)\)' | wc -l)
  flag "$(lvl "$BADCH" 1 1)" "Canais não-SVRCONN com problema (RETRYING/STOPPED/PAUSED): $BADCH"
  echo; echo "--- Listener(s) ---"
  mqsc "DISPLAY LSSTATUS(*) STATUS PORT" | recs | while IFS= read -r l; do echo "  $(printf '%s' "$l" | ga LISTENER) porta $(printf '%s' "$l" | ga PORT): $(printf '%s' "$l" | ga STATUS)"; done

  # ============================ 7. OUTRAS FILAS ===============================
  hr "6. OUTRAS FILAS COM MENSAGENS NO QUEUE MANAGER (top $TOPN)"
  DLQ=$(mqsc "DISPLAY QMGR DEADQ" | recs | head -1 | ga DEADQ)
  OQ=$(mqsc "DISPLAY QLOCAL(*) CURDEPTH MAXDEPTH WHERE(CURDEPTH GT 0)" | recs)
  [ -z "$(printf '%s' "$OQ" | grep -v 'QUEUE(SYSTEM\.')" ] && echo "  Nenhuma fila de aplicação com mensagens agora."
  printf '%s\n' "$OQ" | while IFS= read -r l; do
    n=$(printf '%s' "$l" | ga QUEUE); d=$(printf '%s' "$l" | ga CURDEPTH); m=$(printf '%s' "$l" | ga MAXDEPTH)
    case "$n" in SYSTEM.*) [ "$n" != "$DLQ" ] && continue ;; esac
    echo "$d $m $n"
  done | sort -rn | head -n "$TOPN" | awk -v dlq="$DLQ" '{p=($2>0)?$1*100/$2:0; printf "  %8d msgs  %5.1f%% de %-8d %s%s\n",$1,p,$2,$3,($3==dlq)?"   <== DEAD LETTER QUEUE":""}'
  echo "Dead letter queue: ${DLQ:-não configurada no queue manager}"
  DLD=""; [ -n "$DLQ" ] && DLD=$(mqsc "DISPLAY QLOCAL('$DLQ') CURDEPTH" | recs | head -1 | ga CURDEPTH)
  [ -n "$DLD" ] && [ "$DLD" -gt 0 ] 2>/dev/null && { flag 1 "Dead letter queue $DLQ com $DLD mensagens"; dx "DLQ ($DLQ) tem $DLD msgs: mensagens não entregues; ver cabeçalho MQDLH (motivo) com o admin MQ."; }

  # ============================ DIAGNÓSTICO ===================================
  if [ "$DEPTH" -eq 0 ] && [ "${D2:-0}" -eq 0 ]; then
    dx "Fila VAZIA agora: o alerta de profundidade já normalizou; a causa do acúmulo anterior não pode ser inferida só pelo estado atual."
    [ "$IP" -eq 0 ] && dx "Sem consumidor conectado neste instante (IPPROCS=0): comum em consumidores batch/intermitentes que conectam, drenam e desconectam. Se o alerta se repete, confirmar com o dono da aplicação consumidora o horário/frequência da rotina."
    dx "Para apurar o incidente passado: pedir ao admin MQ o AMQERR01.LOG da janela do alerta e habilitar monitoramento (ALTER QLOCAL('$QUEUE') MONQ(MEDIUM)) para ter MSGAGE/último GET/PUT nos próximos eventos; rode este script DURANTE o alerta."
  fi
  [ "$GETS" = DISABLED ] && { dx "GET está INIBIDO (GET(DISABLED)) na fila: consumidores não conseguem ler. Reabilitar com ALTER QLOCAL('$QUEUE') GET(ENABLED) via admin MQ."; flag 2 "Fila com GET(DISABLED)"; }
  [ "$PUTS" = DISABLED ] && dx "PUT inibido (PUT(DISABLED)): produtores não conseguem gravar."
  if [ "$USAGE" != XMITQ ]; then
    if [ "$DEPTH" -gt 0 ] && [ "$IP" -eq 0 ]; then
      dx "SEM CONSUMIDOR: IPPROCS=0, ninguém está com a fila aberta para leitura. Aplicação consumidora parada/desconectada/sem trigger - acionar o dono da aplicação consumidora e conferir se o serviço está no ar."
      flag 2 "Fila $QUEUE sem consumidor (IPPROCS=0) com $DEPTH msgs"
    elif [ "$DEPTH" -gt 0 ] && [ "$IP" -gt 0 ] && [ "$GETMOVED" = 0 ] && [ "$DELTA" -ge 0 ]; then
      dx "CONSUMIDOR TRAVADO/LENTO: há $IP consumidor(es) conectado(s) mas nenhum GET na janela e a fila não drena. Verificar a aplicação consumidora (threads presas, lock em banco, dependência fora, listener pausado). Ver última atividade do GET: ${GAGE:+$(fdur "$GAGE") atrás}."
      flag 2 "Consumidor conectado mas sem consumir (IPPROCS=$IP, sem GET na janela)"
    elif [ "$DEPTH" -gt 0 ] && [ "$IP" -gt 0 ] && [ "$DELTA" -gt 0 ]; then
      dx "PRODUÇÃO > CONSUMO: fila cresce mesmo com consumidor ativo (+${RATE} msgs/min). Capacidade do consumidor insuficiente ou pico de carga: avaliar mais instâncias/threads do consumidor e causa do pico no produtor."
      flag 1 "Fila crescendo com consumidor ativo (+${RATE}/min)"
    elif [ "$DEPTH" -gt 0 ] && [ "$IP" -gt 0 ] && [ "$DELTA" -lt 0 ]; then
      dx "Consumidor ativo e fila DRENANDO (${RATE} msgs/min): backlog em recuperação; monitorar. Se persistir, validar capacidade do consumidor."
    elif [ "$DEPTH" -gt 0 ] && [ "$DELTA" -eq 0 ] && [ "$GETMOVED" = 1 ]; then
      dx "Consumo e produção equilibrados, mas há backlog de $DEPTH msgs: consumidor acompanha a entrada sem reduzir o acúmulo."
    fi
    { [ "$UNC" = YES ] || { [ "${UNC:-0}" -gt 0 ] 2>/dev/null; }; } && { dx "Existem msgs NÃO COMMITADAS (UNCOM=$UNC): transação pendente de produtor/consumidor (unidade de trabalho aberta). Identificar o handle pelo PID/usuário da seção 4."; flag 1 "Mensagens não commitadas na fila (UNCOM=$UNC)"; }
  else
    dx "Fila de transmissão: o consumidor é o canal sender. Se os canais acima estão RUNNING e a fila cresce, checar rede/QM remoto/lentidão no destino."
  fi
  [ "$PCT" -ge 80 ] 2>/dev/null && dx "Fila a ${PCT}% do MAXDEPTH: risco de fila cheia (MQRC 2053 - produtores passarão a falhar)."
  [ -n "$MAGE" ] && [ "$MAGE" -gt 3600 ] 2>/dev/null && dx "Mensagem mais antiga com $(fdur "$MAGE"): consumo atrasado/parado há bastante tempo."
fi
fi   # NOACCESS=0

# ============================ LOGS / DISCO ===================================
hr "7. LOGS DE ERRO DO MQ E DISCO"
df -hP /var/mqm /var/mqm/log 2>/dev/null | awk '!s[$0]++'
FSP=$(df -P /var/mqm 2>/dev/null | awk 'NR==2{print $5+0}')
[ -n "$FSP" ] && flag "$(lvl "$FSP" 85 95)" "Filesystem do /var/mqm: ${FSP}% usado"
[ -n "$FSP" ] && [ "$FSP" -ge 90 ] && dx "/var/mqm com ${FSP}%: disco cheio impede o MQ de gravar (logs/persistência) e trava filas - acionar SO/Unix."
LOGF=""
for d in /var/mqm/qmgrs/*; do
  [ -d "$d" ] || continue; b=$(basename "$d")
  [ -n "$QM" ] && [ "$(norm "$b")" = "$(norm "$QM")" ] && LOGF="$d/errors/AMQERR01.LOG"
done
[ -z "$LOGF" ] && LOGF=/var/mqm/errors/AMQERR01.LOG
if [ -r "$LOGF" ]; then
  echo "Arquivo: $LOGF ($(ls -lh "$LOGF" | awk '{print $5, $6, $7, $8}'))"
  echo "Códigos AMQ mais frequentes nas últimas 2000 linhas:"
  tail -n 2000 "$LOGF" | grep -o 'AMQ[0-9]\{4,5\}[EIW]' | sort | uniq -c | sort -rn | head -8 | sed 's/^/  /'
  echo "Últimas ocorrências de erro/aviso:"
  tail -n 400 "$LOGF" | grep -E 'AMQ[0-9]{4,5}[EW]:' | tail -n 8 | cut -c1-190 | sed 's/^/  /'
  echo "Menções à fila '$QUEUE' no log:"
  tail -n 3000 "$LOGF" | grep -i -F -- "$QUEUE" | tail -n 5 | cut -c1-190 | sed 's/^/  /'
else
  echo "Log $LOGF sem permissão de leitura (grupo mqm) ou inexistente."
  if [ "${D2:-0}" -gt 0 ] 2>/dev/null || printf '%s' "$SUMMARY" | grep -q 'CRITICO\|ATENCAO'; then
    dx "Logs do MQ ilegíveis para '$ME': pedir ao admin MQ o trecho recente de $LOGF (procurar AMQ9xxx de canal e AMQ7xxx de aplicação)."
  fi
fi

# ============================ DIRECIONAMENTO =================================
hr "8. DIAGNÓSTICO E DIRECIONAMENTO DA TRATATIVA"
echo "Queue manager: ${QM:-n/d} | Fila: $QUEUE"
[ "$NOACCESS" = 0 ] && echo "Profundidade: ${D2:-$DEPTH} (${PCT}% de $MAXD) | Consumidores: $IP | Produtores: $OP | Tendência: ${TREND:-n/d}"
echo
if [ -n "$DX" ]; then echo "Causa provável / ações:"; printf '%s' "$DX"; else echo "Nenhuma causa evidente identificada com as informações disponíveis."; fi
echo
echo "Acionar:"
echo "  - Consumidor/produtor (aplicação): usar APLICACAO, USUARIO e ORIGEM (IP) da seção 4 -> $(team_for_user "$ME")"
echo "  - Queue manager, canais, listener, DLQ: $(team_for_user mqm)"
echo "  - Disco/SO (/var/mqm): $(team_for_user root)"
echo "Observação: nenhuma mensagem foi lida, movida ou removida; nada foi alterado. Qualquer ação (limpar fila, reiniciar canal/app) deve ser feita pelo dono."

hr "9. RESUMO"
printf '%s' "$SUMMARY"
NC=$(printf '%s' "$SUMMARY" | grep -c 'CRITICO'); NA=$(printf '%s' "$SUMMARY" | grep -c 'ATENCAO')
echo
if [ "$NC" -gt 0 ]; then echo "STATUS GERAL: CRÍTICO ($NC crítico(s), $NA atenção)"
elif [ "$NA" -gt 0 ]; then echo "STATUS GERAL: ATENÇÃO ($NA ponto(s) de atenção)"
else echo "STATUS GERAL: OK"; fi
echo "Análise concluída."
EOF

# --- Execução via SSH -------------------------------------------------------
run_ssh() {
  local rcmd="bash -s -- '${QMHINT}' '${QUEUE}' '${INT}' '${TOPN}'"
  if command -v sshpass >/dev/null 2>&1; then
    SSHPASS="$PASS" sshpass -e ssh "${SSH_OPTS[@]}" "$USR@$HOST" "$rcmd" <<<"$REMOTE"
  else
    local ap; ap=$(mktemp); chmod 700 "$ap"
    printf '#!/bin/sh\necho "$SSH_PW"\n' >"$ap"
    SSH_PW="$PASS" SSH_ASKPASS="$ap" SSH_ASKPASS_REQUIRE=force DISPLAY=:0 \
      setsid -w ssh "${SSH_OPTS[@]}" -o PreferredAuthentications=password,keyboard-interactive \
      "$USR@$HOST" "$rcmd" <<<"$REMOTE"
    local rc=$?; rm -f "$ap"; return $rc
  fi
}

if [ -n "$OUT" ]; then run_ssh 2>&1 | tee "$OUT"; else run_ssh 2>&1; fi

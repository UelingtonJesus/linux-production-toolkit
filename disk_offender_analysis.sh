#!/bin/bash
# =============================================================================
# disk_offender_analysis.sh
# Conecta via SSH em um host, analisa o uso de disco de um filesystem (ex: /opt)
# e identifica: diretório ofensor, arquivos ofensores, owner (usuário/grupo),
# processo/ferramenta dona e pacote, para direcionamento da tratativa.
#
# Uso:
#   ./disk_offender_analysis.sh            (sem parâmetros: modo interativo, pergunta tudo)
#   ./disk_offender_analysis.sh -H <host|ip> -u <user> [-p <senha>] [-m /opt] [-t 85] [-P 22] [-o relatorio.txt]
#
#   -H  host ou IP                                   (obrigatório)
#   -u  usuário SSH                                  (obrigatório)
#   -p  senha (se omitida, será solicitada sem eco; também lê env SSH_PASS)
#   -m  mountpoint/diretório a analisar (ex: /opt). Se omitido, analisa
#       todos os filesystems acima do limiar (-t)
#   -t  limiar de uso % para auto-detecção (padrão 85)
#   -P  porta SSH (padrão 22)
#   -o  salva também o relatório em arquivo
#
# Operação somente leitura. Se o usuário não for root, usa sudo (sem senha ou
# com a mesma senha informada) para enxergar todos os diretórios.
# =============================================================================

HOST=""; USR=""; PASS="${SSH_PASS:-}"; MNT=""; THR=85; PORT=22; OUT=""

usage() { sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

while getopts "H:u:p:m:t:P:o:h" o; do
  case $o in
    H) HOST=$OPTARG ;; u) USR=$OPTARG ;; p) PASS=$OPTARG ;; m) MNT=$OPTARG ;;
    t) THR=$OPTARG ;;  P) PORT=$OPTARG ;; o) OUT=$OPTARG ;; *) usage ;;
  esac
done

# Modo interativo: pergunta o que não foi passado por parâmetro
INTERATIVO=0
if [ -z "$HOST" ] || [ -z "$USR" ]; then
  INTERATIVO=1
  echo "=== Análise de disco remota ===" >&2
fi
while [ -z "$HOST" ]; do read -rp "Host ou IP: " HOST; done
while [ -z "$USR" ];  do read -rp "Usuário SSH: " USR; done
if [ -z "$PASS" ]; then
  while [ -z "$PASS" ]; do read -rsp "Senha de $USR@$HOST: " PASS; echo >&2; done
fi
if [ "$INTERATIVO" = 1 ] && [ -z "$MNT" ]; then
  read -rp "Diretório/filesystem a analisar (ex: /opt) [Enter = detectar automaticamente]: " MNT
  read -rp "Porta SSH [$PORT]: " P_IN; PORT=${P_IN:-$PORT}
  SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
            -o LogLevel=ERROR -o ConnectTimeout=15 -p "$PORT")
  echo "Conectando em $USR@$HOST:$PORT ..." >&2
fi

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o LogLevel=ERROR -o ConnectTimeout=15 -p "$PORT")

# --- Script remoto (executado via stdin do ssh) ------------------------------
read -r -d '' REMOTE <<'EOF'
MNT="$1"; THR="$2"
export LC_ALL=C

if [ "$(id -u)" = 0 ]; then
  SUDO() { "$@" </dev/null; }
elif sudo -n true 2>/dev/null; then
  SUDO() { sudo -n "$@" </dev/null; }
else
  SUDO() { "$@" </dev/null; }   # usuário comum (cenário esperado)
fi
PRIV=$(SUDO id -u 2>/dev/null); NOROOT=0
ME=$(id -un)
[ "$PRIV" = 0 ] || { NOROOT=1; echo "INFO: executando como '$ME' (sem root). Diretórios de outros owners (ex: oracle, weblogic) podem estar ilegíveis: serão listados com o owner para direcionamento."; }

# Owner (usuário) -> time responsável
team_for_user() {
  case "$1" in
    root|bin|daemon|sys|adm)        echo "SO/Unix" ;;
    oracle|grid|ora*|postgres|mysql|db2*|dasusr*|sybase|mongo*|idsldap) echo "DBA / Banco de Dados" ;;
    weblogic|wls*|jboss|wildfly|tomcat|was|wasadmin|mqm|activemq|kafka|rabbitmq) echo "Middleware" ;;
    nagios|monitoracao|zabbix)      echo "Monitoração" ;;
    nessus|tenable)                 echo "Segurança da Informação" ;;
    elastic*|logstash|kibana)       echo "Observabilidade/Logs" ;;
    "$ME")                          echo "Time do usuário atual ($ME) - dono da aplicação" ;;
    *)                              echo "Owner '$1' (identificar time responsável pela aplicação)" ;;
  esac
}

# Mapa de ferramentas conhecidas por caminho -> "ferramenta|time/ação"
tool_info() {
  local p; p=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
  case "$p" in
    *nessus*)                     echo "Tenable Nessus Agent|Segurança da Informação / Gestão de Vulnerabilidades (Tenable). Validar nível de log/debug (nessusd.dump) e tamanho do agent.db; não remover agent.db manualmente." ;;
    */bmc/*|*bladelogic*)         echo "BMC BladeLogic|Time BMC / Automação de servidores." ;;
    */ibm/ldap*|*/ibm/tds*|*idsldap*|*tdsdb2*) echo "IBM Tivoli Directory Server (LDAP)|Time de Diretório/LDAP (IBM TDS) e DBA DB2." ;;
    */ibm/*)                      echo "Produto IBM|Time responsável pela aplicação IBM instalada em /opt/ibm." ;;
    */vrts*|*veritas*)            echo "Veritas (VCS/SF)|Time de Storage/Cluster (Veritas)." ;;
    */ds_agent*)                  echo "Trend Micro Deep Security Agent|Segurança / Antivírus (Trend Micro)." ;;
    */nagios*|*/monitoracao*)     echo "Nagios / Monitoração|Time de Monitoração (OSS)." ;;
    */oracle*|*/ora[0-9]*)        echo "Oracle|DBA Oracle." ;;
    */tomcat*|*/jboss*|*/wildfly*|*/weblogic*|*/websphere*) echo "Servidor de aplicação Java|Time da aplicação / Middleware." ;;
    */activemq*|*/kafka*|*/rabbitmq*) echo "Mensageria|Time de Middleware/Mensageria." ;;
    */elastic*|*/logstash*|*/kibana*) echo "Stack Elastic|Time de Observabilidade/Logs." ;;
    */nsr*|*networker*)           echo "EMC NetWorker (backup)|Time de Backup." ;;
    *)                            echo "" ;;
  esac
}

hr()  { printf '\n%s\n %s\n%s\n' "================================================================" "$1" "================================================================"; }
hum() { awk -v b="$1" 'BEGIN{s="B KB MB GB TB";split(s,u," ");i=1;while(b>=1024&&i<5){b/=1024;i++}printf "%.1f%s",b,u[i]}'; }

hr "1. HOST"
echo "Host.....: $(hostname -f 2>/dev/null || hostname)"
OSN=$(. /etc/os-release 2>/dev/null; echo "$PRETTY_NAME")
[ -z "$OSN" ] && OSN=$(cat /etc/redhat-release /etc/SuSE-release /etc/issue 2>/dev/null | head -1)
echo "SO.......: ${OSN:-n/d} / kernel $(uname -r)"
echo "Uptime...: $(uptime -p 2>/dev/null || uptime)"
echo "Data.....: $(date '+%F %T %Z')"

hr "2. FILESYSTEMS (df)"
df -hP -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null
echo; echo "--- inodes ---"
df -iP -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | awk 'NR==1||$5+0>=70'

# Alvos
TARGETS=""
if [ -n "$MNT" ]; then
  TARGETS="$MNT"
else
  TARGETS=$(df -P -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | awk -v t="$THR" 'NR>1 && $5+0>=t {print $6}')
  [ -z "$TARGETS" ] && TARGETS=$(df -P -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | awk 'NR>1{print $5+0, $6}' | sort -rn | head -1 | cut -d' ' -f2-)
fi

for T in $TARGETS; do
  [ -d "$T" ] || { echo "Diretório $T não existe"; continue; }
  M=$(df -P "$T" | awk 'NR==2{print $6}')
  USEP=$(df -P "$T" | awk 'NR==2{print $5}')
  hr "ANÁLISE: $T  (filesystem montado em $M, uso $USEP)"
  df -hP "$T" | tail -1 | awk '{printf "Dispositivo: %s | Tamanho: %s | Usado: %s | Livre: %s\n",$1,$2,$3,$4}'
  echo "Tipo FS: $(findmnt -no FSTYPE "$M" 2>/dev/null)  | LVM/dev: $(findmnt -no SOURCE "$M" 2>/dev/null)"

  # ---- 3. Drill-down do diretório ofensor ----
  hr "3. DIRETÓRIO OFENSOR (drill-down a partir de $T)"
  CUR="$T"; OFFENDER="$T"
  for depth in 1 2 3 4 5 6; do
    LIST=$(SUDO du -xk --max-depth=1 "$CUR" 2>/dev/null | sort -rn)
    TOTAL=$(echo "$LIST" | head -1 | awk '{print $1}')
    [ "$depth" = 1 ] && TOT0=$TOTAL
    echo "--- $CUR  (total $(hum $((TOTAL*1024)))) ---"
    echo "$LIST" | sed 1d | head -8 | while read -r k p; do
      printf "  %9s  %5.1f%%  %s\n" "$(hum $((k*1024)))" "$(awk -v a="$k" -v b="$TOTAL" 'BEGIN{print (b>0)?a*100/b:0}')" "$p"
    done
    NEXT=$(echo "$LIST" | sed 1d | head -1)
    NK=$(echo "$NEXT" | awk '{print $1}'); NP=$(echo "$NEXT" | cut -f2-)
    [ -z "$NP" ] && break
    OFFENDER="$NP"
    # continua descendo apenas se o maior filho concentra >= 50% e é diretório
    if [ -d "$NP" ] && [ "${TOTAL:-0}" -gt 0 ] && [ $((NK*100/TOTAL)) -ge 50 ]; then CUR="$NP"; else break; fi
  done
  # Diferença df x du (espaço que o usuário não consegue enxergar)
  DFUSED=$(df -Pk "$M" | awk 'NR==2{print $3}')
  if [ "$T" = "$M" ] && [ -n "$TOT0" ] && [ "$DFUSED" -gt 0 ]; then
    GAP=$((DFUSED-TOT0))
    echo; echo "df usado: $(hum $((DFUSED*1024))) | visível via du: $(hum $((TOT0*1024))) | diferença: $(hum $((GAP*1024)))"
    if [ $((GAP*100/DFUSED)) -ge 5 ]; then
      echo "  ATENÇÃO: >5% do espaço não é visível para o usuário '$ME'. Causas prováveis: diretórios de outros owners sem permissão (listados abaixo),"
      echo "           arquivos deletados ainda abertos por processos de outros usuários, ou reserva/metadados do filesystem."
    fi
  fi
  echo; echo ">>> Diretório ofensor: $OFFENDER"
  [ -d "$OFFENDER" ] && ls -ld "$OFFENDER"

  # ---- 3b. Diretórios ilegíveis (podem esconder o ofensor) ----
  hr "3b. DIRETÓRIOS SEM PERMISSÃO DE LEITURA em $M (owner -> time)"
  DENIED=$(du -xk --max-depth=1 "$M" 2>&1 >/dev/null </dev/null | sed -n "s/^du: cannot read directory '\(.*\)': Permission denied$/\1/p" | sort -u | head -200)
  if [ -z "$DENIED" ]; then echo "Nenhum - todo o filesystem é legível por '$ME'."; else
    echo "$DENIED" | while read -r d; do printf '%s\t%s\n' "$(stat -c '%U:%G' "$d" 2>/dev/null)" "$d"; done \
      | sort | awk -F'\t' '{c[$1]++; if(c[$1]<=3) ex[$1]=ex[$1]"\n      "$2} END{for(o in c) printf "  %-22s %d diretório(s)%s\n", o, c[o], ex[o]}' | while IFS= read -r l; do echo "$l"; done
    echo; echo "  Times para acionar (tamanho real desses diretórios só é visível pelo owner/SO com root):"
    echo "$DENIED" | while read -r d; do stat -c '%U' "$d" 2>/dev/null; done | sort -u | while read -r u; do
      printf "    %-14s -> %s\n" "$u" "$(team_for_user "$u")"; done
    echo "  Dica: peça ao owner acima: du -xh --max-depth=1 <diretório> | sort -rh | head"
  fi

  # ---- 4. Maiores arquivos ----
  hr "4. MAIORES ARQUIVOS em $M (top 15)"
  BIG=$(SUDO find "$M" -xdev -type f -size +20M -printf '%s\t%u\t%g\t%TY-%Tm-%Td %TH:%TM\t%p\n' 2>/dev/null | sort -rn | head -15)
  [ -z "$BIG" ] && BIG=$(SUDO find "$M" -xdev -type f -size +1M -printf '%s\t%u\t%g\t%TY-%Tm-%Td %TH:%TM\t%p\n' 2>/dev/null | sort -rn | head -15)
  printf "%-9s %-14s %-14s %-17s %s\n" TAMANHO OWNER GRUPO MODIFICADO ARQUIVO
  echo "$BIG" | while IFS=$'\t' read -r s u g d p; do
    [ -n "$p" ] && printf "%-9s %-14s %-14s %-17s %s\n" "$(hum $s)" "$u" "$g" "$d" "$p"
  done
  TOPFILE=$(echo "$BIG" | head -1 | cut -f5-)

  # ---- 5. Consumo por owner ----
  hr "5. CONSUMO POR OWNER (usuário) em $M"
  SUDO timeout 300 find "$M" -xdev -type f -printf '%u %s\n' 2>/dev/null \
    | awk '{a[$1]+=$2; n[$1]++} END{for(u in a) printf "%d %s %d\n", a[u], u, n[u]}' | sort -rn | head -8 \
    | while read -r s u n; do printf "  %-9s %-16s %s arquivos\n" "$(hum $s)" "$u" "$n"; done

  # ---- 6. Arquivos deletados ainda abertos ----
  hr "6. ARQUIVOS DELETADOS MAS AINDA ABERTOS (espaço não liberado)"
  DEL=$(SUDO find /proc/[0-9]*/fd -mindepth 1 -maxdepth 1 -lname '*(deleted)' -printf '%p|%l\n' 2>/dev/null \
        | awk -F'|' -v m="$M" 'index($2,m)==1 || m=="/"')
  if [ -z "$DEL" ]; then
    if [ "$NOROOT" = 1 ]; then echo "Nenhum nos processos do usuário '$ME'. (Processos de outros usuários não são visíveis sem root: se houver diferença df x du na seção 3, aciona SO/Unix com root: lsof +L1 $M)"; else echo "Nenhum encontrado."; fi
  else
    echo "$DEL" | while IFS='|' read -r fd tgt; do
      pid=$(echo "$fd" | cut -d/ -f3)
      sz=$(SUDO stat -L -c %s "$fd" 2>/dev/null || echo 0)
      printf "%s\t%s\t%s\t%s\n" "$sz" "$pid" "$(ps -o user= -o comm= -p $pid 2>/dev/null | tr -s ' ' '/')" "$tgt"
    done | sort -rn | head -10 | while IFS=$'\t' read -r sz pid uc tgt; do
      printf "  %-9s pid=%-7s user/proc=%-24s %s\n" "$(hum $sz)" "$pid" "$uc" "$tgt"
    done
    echo "  => Reiniciar/recarregar o processo acima libera o espaço."
  fi

  # ---- 7. Processos/ferramenta usando o ofensor ----
  hr "7. PROCESSOS / FERRAMENTA ASSOCIADOS AO OFENSOR"
  APPDIR=$(echo "$OFFENDER" | awk -F/ -v t="$T" 'BEGIN{n=split(t,a,"/")} {out=""; for(i=2;i<=NF && i<=n+1;i++) out=out"/"$i; print out}')
  APPNAME=""; [ -n "$APPDIR" ] && [ "$APPDIR" != "$T" ] && APPNAME=$(basename "$APPDIR")
  PIDS=""
  # (a) por ps (funciona sem root): nome da aplicação ou caminho no comando
  if [ -n "$APPNAME" ]; then
    PIDS="$PIDS $(ps -eo pid=,args= | grep -i -F -- "$APPNAME" | grep -v 'analisa-disco\|grep \|du -xk\|find \|bash -s' | awk '{print $1}')"
  fi
  for P in "$TOPFILE" "$OFFENDER"; do
    [ -z "$P" ] && continue
    PIDS="$PIDS $(SUDO find /proc/[0-9]*/fd -mindepth 1 -maxdepth 1 -lname "$P*" 2>/dev/null | cut -d/ -f3)"
    PIDS="$PIDS $(SUDO find /proc/[0-9]*/cwd -maxdepth 0 -lname "$P*" 2>/dev/null | cut -d/ -f3)"
  done
  PIDS="$PIDS $(ps -eo pid=,args= | grep -F -- "$OFFENDER" | grep -v 'analisa-disco\|grep -F\|du -xk\|find ' | awk '{print $1}')"
  PIDS=$(echo $PIDS | tr ' ' '\n' | sort -un | grep -v '^$')
  if [ -z "$PIDS" ]; then
    if [ "$NOROOT" = 1 ]; then echo "Nenhum processo identificado via ps (nome da aplicação) nem via arquivos abertos do usuário '$ME'. Pode ser dado órfão ou processo de outro usuário com nome diferente."
    else echo "Nenhum processo ativo usando o ofensor (provável dado órfão/legado/backup)."; fi
  else
    ps -o user:14,pid,etime,%cpu,%mem,args -p $(echo $PIDS | tr ' ' ',') 2>/dev/null | cut -c1-200
    echo; echo "Unidades systemd:"
    for p in $PIDS; do systemctl status "$p" 2>/dev/null | head -1; done | sort -u
    echo "Containers docker (se houver):"
    for p in $PIDS; do grep -o 'docker[-/][0-9a-f]\{12\}' /proc/$p/cgroup 2>/dev/null | head -1; done | sort -u
  fi

  # ---- 8. Pacote / tipo de arquivo ----
  hr "8. PACOTE E CLASSIFICAÇÃO"
  if [ -n "$TOPFILE" ]; then
    echo "Maior arquivo: $TOPFILE"
    echo "Pacote: $( (rpm -qf "$TOPFILE" 2>/dev/null || dpkg -S "$TOPFILE" 2>/dev/null) | head -1)"
    if [ -r "$TOPFILE" ]; then echo "Tipo..: $(file -b "$TOPFILE" 2>/dev/null | cut -c1-100)"; else echo "Tipo..: (sem permissão de leitura - rodar com root/sudo)"; fi
  fi
  [ -d "$APPDIR" ] && { echo "Diretório da aplicação (nível 1 sob $T): $APPDIR"; ls -ld "$APPDIR"; }

  # ---- 9. Direcionamento ----
  hr "9. DIRECIONAMENTO DA TRATATIVA"
  OWN=$(stat -c '%U:%G' "${TOPFILE:-$OFFENDER}" 2>/dev/null)
  DOWN=$(stat -c '%U:%G' "$OFFENDER" 2>/dev/null)
  PROC1=$(ps -o user=,comm= -p $(echo $PIDS | awk '{print $1}') 2>/dev/null | head -1)
  echo "Filesystem ......: $M ($USEP)"
  echo "Dir ofensor .....: $OFFENDER  (owner $DOWN)"
  echo "Arquivo ofensor .: ${TOPFILE:-n/d}  (owner $OWN)"
  echo "Processo dono ...: ${PROC1:-nenhum ativo}"
  case "$TOPFILE$OFFENDER" in
    *.log*|*/log/*|*/logs/*|*catalina.out*|*nohup.out*|*.out) DICA="LOG sem rotação/expurgo -> acionar time dono da aplicação para logrotate/compactação/truncate (: > arquivo) - não dar rm se processo estiver com arquivo aberto." ;;
    *core*|*.hprof|*heapdump*|*.dump)                      DICA="CORE/HEAPDUMP -> analisar com time da aplicação e remover após coleta." ;;
    *.tar*|*.gz|*.zip|*.bkp|*.bak|*backup*|*dump*)         DICA="BACKUP/DUMP/ARQUIVO COMPACTADO legado -> validar com owner/backup e mover/remover." ;;
    */docker/*|*/containers/*)                             DICA="DOCKER -> docker system df / prune com autorização do time de plataforma." ;;
    *mysql*|*postgres*|*oracle*|*/data/*|*.ibd|*.dbf)      DICA="BANCO DE DADOS -> acionar DBA (não remover arquivos de dados)." ;;
    *) DICA="Validar com o owner acima o que é o conteúdo; se necessário ampliar o filesystem (LVM/lvextend + resize)." ;;
  esac
  echo "Sugestão ........: $DICA"
  TI=$(tool_info "$OFFENDER/$TOPFILE")
  if [ -n "$TI" ]; then
    echo "Ferramenta ......: ${TI%%|*}"
    echo "Responsável/ação : ${TI#*|}"
  else
    echo "Ferramenta ......: não mapeada (identificar pelo owner/processo acima)"
  fi
  echo "Acionar (owner dir): $(team_for_user "${DOWN%%:*}")  [owner ${DOWN%%:*}, app em ${APPDIR:-$OFFENDER}]"
  [ -n "$PROC1" ] && echo "Acionar (processo) : $(team_for_user "$(echo $PROC1 | awk '{print $1}')")  [processo $PROC1]"
  [ -n "$DENIED" ] && echo "Obs: há diretórios ilegíveis neste filesystem (seção 3b) - o ofensor real pode estar neles."
done
echo; echo "Análise concluída (somente leitura, nada foi alterado)."
EOF

# --- Execução via SSH -------------------------------------------------------
run_ssh() {
  # 1ª linha do stdin = senha (para sudo -S), restante = script remoto
  local rcmd="IFS= read -r SPW; export SPW; bash -s -- '${MNT}' '${THR}'"
  local payload; payload=$(printf '%s\n%s\n' "$PASS" "$REMOTE")
  if command -v sshpass >/dev/null 2>&1; then
    SSHPASS="$PASS" sshpass -e ssh "${SSH_OPTS[@]}" "$USR@$HOST" "$rcmd" <<<"$payload"
  else
    # fallback sem sshpass: SSH_ASKPASS (OpenSSH >= 8.4)
    local ap; ap=$(mktemp); chmod 700 "$ap"
    printf '#!/bin/sh\necho "$SSH_PW"\n' >"$ap"
    SSH_PW="$PASS" SSH_ASKPASS="$ap" SSH_ASKPASS_REQUIRE=force DISPLAY=:0 \
      setsid -w ssh "${SSH_OPTS[@]}" -o PreferredAuthentications=password,keyboard-interactive \
      "$USR@$HOST" "$rcmd" <<<"$payload"
    local rc=$?; rm -f "$ap"; return $rc
  fi
}

if [ -n "$OUT" ]; then run_ssh 2>&1 | tee "$OUT"; else run_ssh 2>&1; fi

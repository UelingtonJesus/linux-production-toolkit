#!/bin/bash
# =============================================================================
# system_health_check.sh
# Conecta via SSH em qualquer servidor Linux e faz um check de saúde com foco
# em CPU e memória, identificando os OFENSORES (processo, usuário, programa e
# ferramenta/aplicação) e o time a acionar. Também resume disco, I/O, swap/OOM,
# processos zumbis/travados, serviços falhos e conexões TCP.
#
# Uso:
#   ./system_health_check.sh          (sem parâmetros: modo interativo, pergunta tudo)
#   ./system_health_check.sh -H <host|ip> -u <user> [-p <senha>] [-P 22] [-i 5] [-n 10] [-o relatorio.txt]
#
#   -H  host ou IP                                   (obrigatório)
#   -u  usuário SSH                                  (obrigatório)
#   -p  senha (se omitida, será solicitada sem eco; também lê env SSH_PASS)
#   -P  porta SSH (padrão 22)
#   -i  intervalo de amostragem em segundos para medir CPU/swap (padrão 5)
#   -n  quantidade de ofensores listados (padrão 10)
#   -o  salva também o relatório em arquivo
#
# Somente leitura e SEM necessidade de root: usa apenas /proc, ps, df e afins.
# Compatível com kernels/distros antigos (ex: EL6) e recentes.
# O consumo de CPU é MEDIDO na janela de amostragem (não é a média de vida do
# processo como no 'ps %cpu'), por isso reflete o que está pesando agora.
# =============================================================================

HOST=""; USR=""; PASS="${SSH_PASS:-}"; PORT=22; INT=5; TOPN=10; OUT=""

usage() { awk 'NR>1 && /^#/{sub(/^# ?/,""); print} NR>1 && !/^#/{exit}' "$0"; exit 1; }

while getopts "H:u:p:P:i:n:o:h" o; do
  case $o in
    H) HOST=$OPTARG ;; u) USR=$OPTARG ;; p) PASS=$OPTARG ;; P) PORT=$OPTARG ;;
    i) INT=$OPTARG ;;  n) TOPN=$OPTARG ;; o) OUT=$OPTARG ;; *) usage ;;
  esac
done

# Modo interativo: pergunta o que não foi passado por parâmetro
INTERATIVO=0
if [ -z "$HOST" ] || [ -z "$USR" ]; then
  INTERATIVO=1
  echo "=== Health check remoto (CPU / Memória / Ofensores) ===" >&2
fi
while [ -z "$HOST" ]; do read -rp "Host ou IP: " HOST; done
while [ -z "$USR" ];  do read -rp "Usuário SSH: " USR; done
if [ -z "$PASS" ]; then
  while [ -z "$PASS" ]; do read -rsp "Senha de $USR@$HOST: " PASS; echo >&2; done
fi
if [ "$INTERATIVO" = 1 ]; then
  read -rp "Porta SSH [$PORT]: " P_IN; PORT=${P_IN:-$PORT}
  read -rp "Intervalo de amostragem em segundos [$INT]: " I_IN; INT=${I_IN:-$INT}
  echo "Conectando em $USR@$HOST:$PORT ..." >&2
fi
case "$INT"  in ''|*[!0-9]*) INT=5 ;; esac
case "$TOPN" in ''|*[!0-9]*) TOPN=10 ;; esac
[ "$INT" -lt 1 ] && INT=1

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o LogLevel=ERROR -o ConnectTimeout=15 -p "$PORT")

# --- Script remoto (executado via stdin do ssh) ------------------------------
read -r -d '' REMOTE <<'EOF'
INT="${1:-5}"; TOPN="${2:-10}"
export LC_ALL=C
ME=$(id -un)
SUMMARY=""
W=$(mktemp -d 2>/dev/null) || { W=/tmp/hc.$$; mkdir -p "$W"; }
trap 'rm -rf "$W"' EXIT

hr()   { printf '\n%s\n %s\n%s\n' "================================================================" "$1" "================================================================"; }
humk() { awk -v k="$1" 'BEGIN{s="KB MB GB TB";split(s,u," ");i=1;while(k>=1024&&i<4){k/=1024;i++}printf "%.1f%s",k,u[i]}'; }
# lvl valor aviso critico  (quanto MAIOR pior)  -> 0/1/2
lvl()  { awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN{print (v+0>=c)?2:((v+0>=w)?1:0)}'; }
# lvl_low valor aviso critico (quanto MENOR pior)
lvl_low() { awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN{print (v+0<=c)?2:((v+0<=w)?1:0)}'; }
flag() { # nivel texto
  local t
  case "$1" in 0) t="[  OK   ]" ;; 1) t="[ATENCAO]" ;; *) t="[CRITICO]" ;; esac
  SUMMARY="${SUMMARY}${t} $2
"
}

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

# Linha de comando -> ferramenta/aplicação
app_id() {
  local a="$1" l n
  l=$(printf '%s' "$a" | tr 'A-Z' 'a-z')
  case "$l" in
    *weblogic.name=*)  n=$(printf '%s' "$a" | grep -o -- '-Dweblogic.Name=[^ ]*' | head -1 | cut -d= -f2); echo "Oracle WebLogic [${n:-?}]" ;;
    *catalina.base=*)  n=$(printf '%s' "$a" | grep -o -- '-Dcatalina.base=[^ ]*' | head -1 | cut -d= -f2); echo "Apache Tomcat [${n:-?}]" ;;
    *jboss*|*wildfly*) echo "JBoss/WildFly" ;;
    *-jar\ *)          n=$(printf '%s' "$a" | grep -o -- '-jar [^ ]*' | head -1 | awk '{print $2}'); echo "Java [jar ${n##*/}]" ;;
    java\ *|*/java\ *) echo "Java (app nao identificada - ver comando)" ;;
    ora_*|*oracle*|*tnslsnr*) echo "Oracle Database/Listener" ;;
    *nessus*)          echo "Tenable Nessus Agent" ;;
    *ds_agent*|*dsa_*) echo "Trend Micro Deep Security Agent" ;;
    *bladelogic*|*rscd*|*/bmc/*) echo "BMC BladeLogic" ;;
    *nrpe*|*nagios*)   echo "Nagios/NRPE" ;;
    *mysqld*|*mariadb*) echo "MySQL/MariaDB" ;;
    *postgres*)        echo "PostgreSQL" ;;
    *mongod*)          echo "MongoDB" ;;
    *redis-server*)    echo "Redis" ;;
    *httpd*|*apache2*|*nginx*) echo "Servidor Web (Apache/Nginx)" ;;
    *splunk*|*filebeat*|*logstash*|*elasticsearch*) echo "Logs/Observabilidade (Splunk/Elastic)" ;;
    *docker*|*containerd*) echo "Docker/containerd" ;;
    *had\ *|*hashadow*|*vxfs*|*/vrts*) echo "Veritas (VCS/SF)" ;;
    *kswapd*)          echo "Kernel (kswapd - pressao de memoria)" ;;
    *kworker*|*ksoftirqd*|*flush-*|*jbd2*|*khugepaged*) echo "Kernel (I/O, rede ou memoria)" ;;
    *sshd*)            echo "SSH (sshd)" ;;
    *rsyslogd*|*syslog-ng*) echo "Syslog" ;;
    *)                 echo "" ;;
  esac
}

team_for_app() { # app user
  case "$1" in
    *WebLogic*|*Tomcat*|*JBoss*|Java*)  echo "Middleware / dono da aplicação (usuário $2)" ;;
    Oracle*|PostgreSQL*|MySQL*|MongoDB*) echo "DBA / Banco de Dados" ;;
    Tenable*|Trend*)                    echo "Segurança da Informação / Antivírus" ;;
    BMC*)                               echo "Time BMC / Automação de servidores" ;;
    Nagios*)                            echo "Monitoração" ;;
    Veritas*)                           echo "Storage/Cluster (Veritas)" ;;
    Kernel*)                            echo "SO/Unix" ;;
    *)                                  team_for_user "$2" ;;
  esac
}

hint_for() { # tipo(cpu|mem) app
  case "$2" in
    *WebLogic*|*Tomcat*|*JBoss*|Java*)
      if [ "$1" = cpu ]; then echo "Coletar 3 thread dumps com ~10s de intervalo (kill -3 <pid> ou jstack), checar threads em loop/stuck e GC excessivo."
      else echo "Comparar RSS x -Xmx, checar vazamento/GC (jmap -histo:live <pid>) e avaliar restart planejado."; fi ;;
    Oracle*)
      if [ "$1" = cpu ]; then echo "Acionar DBA: identificar SQLs/sessões (AWR/ASH, V\$SESSION) consumindo CPU."
      else echo "Acionar DBA: validar SGA/PGA (sga_target, pga_aggregate_target) frente à RAM do servidor."; fi ;;
    Kernel*kswapd*) echo "Pressão de memória: ver top consumidores de memória/swap abaixo." ;;
    Kernel*)        echo "Atividade de kernel alta: checar I/O wait, rede e swap (seções abaixo)." ;;
    *)
      if [ "$1" = cpu ]; then echo "Ver threads com 'top -H -p <pid>' / 'strace -c -p <pid>'; validar com o dono se a carga é esperada."
      else echo "Validar com o dono da aplicação; repetir a coleta em alguns minutos para ver se o consumo cresce (vazamento)."; fi ;;
  esac
}

resolve_user() { # nome-ou-uid -> nome
  case "$1" in
    ''|*[!0-9]*) echo "$1" ;;
    *) getent passwd "$1" 2>/dev/null | cut -d: -f1 | grep . || echo "$1" ;;
  esac
}

# ----------------------------------------------------------------------------
HZ=$(getconf CLK_TCK 2>/dev/null || echo 100)
NCPU=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null); [ "${NCPU:-0}" -ge 1 ] 2>/dev/null || NCPU=1

hr "1. HOST"
OSN=$(. /etc/os-release 2>/dev/null; echo "$PRETTY_NAME")
[ -z "$OSN" ] && OSN=$(cat /etc/redhat-release /etc/SuSE-release /etc/issue 2>/dev/null | head -1)
UPS=$(cut -d. -f1 /proc/uptime)
echo "Host.....: $(hostname -f 2>/dev/null || hostname)"
echo "SO.......: ${OSN:-n/d} / kernel $(uname -r)"
echo "Uptime...: $((UPS/86400)) dias, $((UPS%86400/3600))h $((UPS%3600/60))min"
echo "Data.....: $(date '+%F %T %Z')"
echo "CPU......: $NCPU vCPU - $(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2 | sed 's/^ *//')"
grep -q '^flags.*hypervisor' /proc/cpuinfo 2>/dev/null && echo "Tipo.....: máquina virtual" || echo "Tipo.....: físico (ou hypervisor oculto)"
echo "Sessões..: $(who 2>/dev/null | wc -l) usuário(s) logado(s) | Executando como: $ME"
[ "$(id -u)" = 0 ] || echo "INFO: sem root (esperado). A análise usa apenas /proc e ps, que são legíveis por qualquer usuário."

# ---- Amostragem ----
echo; echo "Coletando amostra de ${INT}s (CPU, swap, processos)..."
snap() {
  head -1 /proc/stat > "$W/stat$1"
  cat /proc/[0-9]*/stat > "$W/p$1" 2>/dev/null
  grep -E '^pswp(in|out) ' /proc/vmstat > "$W/vm$1" 2>/dev/null
  cut -d' ' -f1 /proc/uptime > "$W/up$1"
}
snap 1; sleep "$INT"; snap 2
ps -eo pid=,uid=,rss=,nlwp=,etime= > "$W/ps.map" 2>/dev/null
ps -eo pid=,ppid=,stat=,comm= > "$W/ps2.map" 2>/dev/null
REAL=$(awk 'NR==FNR{a=$1;next}{print $1-a}' "$W/up1" "$W/up2"); [ -z "$REAL" ] && REAL=$INT
awk -v z="$REAL" 'BEGIN{exit !(z>0)}' || REAL=$INT

getent passwd 2>/dev/null | awk -F: '{print $3,$1}' > "$W/uid.map"
[ -s "$W/uid.map" ] || awk -F: '{print $3,$1}' /etc/passwd > "$W/uid.map" 2>/dev/null

# tabela por processo: pid user %cpu(100=1core) rssKB threads etime comm
awk -v hz="$HZ" -v iv="$REAL" -v UM="$W/uid.map" -v PM="$W/ps.map" -v P1="$W/p1" -v P2="$W/p2" '
function parse(l,   rest,a,cm,pid){
  pid=l; sub(/ .*/,"",pid)
  cm=l; sub(/^[0-9]+ \(/,"",cm); sub(/\) [A-Za-z] .*$/,"",cm); gsub(/ /,"_",cm)
  rest=l; sub(/^.*\) /,"",rest); split(rest,a," ")
  PID=pid; COMM=cm; TK=a[12]+a[13]
}
FILENAME==UM {un[$1]=$2; next}
FILENAME==PM {uid[$1]=$2; rss[$1]=$3; thr[$1]=$4; et[$1]=$5; next}
FILENAME==P1 {parse($0); t1[PID]=TK; next}
FILENAME==P2 {parse($0); if((PID in t1) && (PID in uid)){ d=TK-t1[PID]; if(d<0)d=0; u=(uid[PID] in un)?un[uid[PID]]:uid[PID];
  printf "%s %s %.1f %d %s %s %s\n", PID,u,d*100/(hz*iv),rss[PID],thr[PID],et[PID],COMM } }
' "$W/uid.map" "$W/ps.map" "$W/p1" "$W/p2" > "$W/proc.tbl"

# =============================== CPU =========================================
hr "2. CPU"
read -r L1 L5 L15 _ < /proc/loadavg
LPC=$(awk -v l="$L5" -v n="$NCPU" 'BEGIN{printf "%.2f", l/n}')
echo "Load average (1/5/15 min): $L1 / $L5 / $L15   |  vCPUs: $NCPU  |  load5 por vCPU: $LPC"
read -r CUS CSY CWA CST CID <<<"$(cat "$W/stat1" "$W/stat2" | awk '
  NR==1{for(i=2;i<=9;i++)a[i]=$i+0}
  NR==2{for(i=2;i<=9;i++){d[i]=$i-a[i]; t+=d[i]}
        if(t<=0)t=1
        printf "%.1f %.1f %.1f %.1f %.1f", (d[2]+d[3])*100/t, (d[4]+d[7]+d[8])*100/t, d[6]*100/t, d[9]*100/t, d[5]*100/t}')"
CBUSY=$(awk -v i="$CID" 'BEGIN{printf "%.1f", 100-i}')
echo "Uso de CPU na janela de ${INT}s: user=${CUS}%  sys=${CSY}%  iowait=${CWA}%  steal=${CST}%  idle=${CID}%  (ocupada: ${CBUSY}%)"
flag "$(lvl "$LPC" 1 2)"     "Load médio 5min por vCPU: $LPC"
flag "$(lvl "$CBUSY" 80 90)" "CPU ocupada: ${CBUSY}% (user ${CUS}% / sys ${CSY}%)"
flag "$(lvl "$CWA" 20 40)"   "I/O wait: ${CWA}% (alto = disco/storage lento)"
flag "$(lvl "$CST" 10 25)"   "Steal: ${CST}% (alto = contenção no hypervisor)"

sort -k3 -nr "$W/proc.tbl" > "$W/cpu.sorted"
echo; echo "--- TOP $TOPN PROCESSOS POR CPU (100% = 1 vCPU inteiro; capacidade total = $((NCPU*100))%) ---"
printf "%-7s %-12s %7s %6s %9s %5s %-12s %s\n" PID USUARIO "%CPU" "%CAP" RSS THR UPTIME FERRAMENTA/APLICACAO
head -n "$TOPN" "$W/cpu.sorted" | while read -r pid user pct rss thr et comm; do
  user=$(resolve_user "$user")
  args=$(ps -o args= -p "$pid" 2>/dev/null | head -1); app=$(app_id "$args")
  printf "%-7s %-12s %7s %6s %9s %5s %-12s %s\n" "$pid" "$user" "$pct" "$(awk -v p="$pct" -v n="$NCPU" 'BEGIN{printf "%.1f",p/n}')" "$(humk "$rss")" "$thr" "$et" "${app:-$comm}"
  printf "        cmd: %s\n" "$(printf '%s' "$args" | cut -c1-140)"
done

echo; echo "--- CPU POR USUÁRIO (soma de todos os processos) ---"
printf "%-14s %9s %6s %10s %s\n" USUARIO "%CPU" "%CAP" "RSS" PROCESSOS
awk '{c[$2]+=$3; m[$2]+=$4; n[$2]++} END{for(u in c) printf "%s %.1f %d %d\n",u,c[u],m[u],n[u]}' "$W/proc.tbl" | sort -k2 -nr | head -5 \
 | while read -r u c m n; do printf "%-14s %9s %6s %10s %s\n" "$(resolve_user "$u")" "$c" "$(awk -v p="$c" -v nc="$NCPU" 'BEGIN{printf "%.1f",p/nc}')" "$(humk "$m")" "$n"; done

echo; echo "--- CPU POR PROGRAMA (agrupa todas as instâncias, ex: vários 'java') ---"
printf "%-22s %9s %6s %10s %s\n" PROGRAMA "%CPU" "%CAP" "RSS" INSTANCIAS
awk '{c[$7]+=$3; m[$7]+=$4; n[$7]++} END{for(p in c) printf "%s %.1f %d %d\n",p,c[p],m[p],n[p]}' "$W/proc.tbl" | sort -k2 -nr | head -5 \
 | while read -r p c m n; do printf "%-22s %9s %6s %10s %s\n" "$p" "$c" "$(awk -v x="$c" -v nc="$NCPU" 'BEGIN{printf "%.1f",x/nc}')" "$(humk "$m")" "$n"; done

# ============================== MEMÓRIA ======================================
hr "3. MEMÓRIA E SWAP"
mi() { awk -v k="$1:" '$1==k{print $2}' /proc/meminfo; }
MT=$(mi MemTotal); MF=$(mi MemFree); MB=$(mi Buffers); MC=$(mi Cached); MA=$(mi MemAvailable)
ST=$(mi SwapTotal); SF=$(mi SwapFree)
[ -z "$MA" ] && MA=$((MF+MB+MC))
MU=$((MT-MA)); MUP=$((MU*100/MT)); MAP=$((MA*100/MT))
SU=$((ST-SF)); SUP=0; [ "${ST:-0}" -gt 0 ] && SUP=$((SU*100/ST))
echo "RAM total........: $(humk "$MT")"
echo "Em uso (real)....: $(humk "$MU")  (${MUP}%)  <- exclui cache/buffers recuperáveis"
echo "Cache + buffers..: $(humk $((MB+MC)))"
echo "Disponível.......: $(humk "$MA")  (${MAP}%)"
echo "Swap.............: $(humk "${ST:-0}") total, $(humk "$SU") usado (${SUP}%)"
read -r SWI SWO <<<"$(cat "$W/vm1" "$W/vm2" 2>/dev/null | awk -v iv="$REAL" '{if(NR<=2)a[$1]=$2; else d[$1]=$2-a[$1]} END{printf "%.0f %.0f", d["pswpin"]/iv, d["pswpout"]/iv}')"
SWI=${SWI:-0}; SWO=${SWO:-0}
echo "Atividade de swap: in=${SWI} páginas/s  out=${SWO} páginas/s (na janela de ${INT}s)"
flag "$(lvl_low "$MAP" 15 8)" "Memória disponível: ${MAP}% ($(humk "$MA") de $(humk "$MT"))"
[ "${ST:-0}" -gt 0 ] && flag "$(lvl "$SUP" 30 70)" "Swap usado: ${SUP}%"
[ "$SWO" -gt 0 ] 2>/dev/null && flag 1 "Swap ATIVO agora (swap-out ${SWO} pág/s) - pressão de memória em curso"

sort -k4 -nr "$W/proc.tbl" > "$W/mem.sorted"
echo; echo "--- TOP $TOPN PROCESSOS POR MEMÓRIA (RSS) ---"
printf "%-7s %-12s %9s %6s %5s %-12s %s\n" PID USUARIO RSS "%MEM" THR UPTIME FERRAMENTA/APLICACAO
head -n "$TOPN" "$W/mem.sorted" | while read -r pid user pct rss thr et comm; do
  user=$(resolve_user "$user")
  args=$(ps -o args= -p "$pid" 2>/dev/null | head -1); app=$(app_id "$args")
  printf "%-7s %-12s %9s %6s %5s %-12s %s\n" "$pid" "$user" "$(humk "$rss")" "$(awk -v r="$rss" -v t="$MT" 'BEGIN{printf "%.1f",r*100/t}')" "$thr" "$et" "${app:-$comm}"
  printf "        cmd: %s\n" "$(printf '%s' "$args" | cut -c1-140)"
done
echo "(RSS inclui memória compartilhada: a soma pode ultrapassar a RAM em apps com muita memória compartilhada, ex: Oracle SGA)"

echo; echo "--- MEMÓRIA POR USUÁRIO ---"
printf "%-14s %10s %6s %s\n" USUARIO RSS "%MEM" PROCESSOS
awk '{m[$2]+=$4; n[$2]++} END{for(u in m) printf "%s %d %d\n",u,m[u],n[u]}' "$W/proc.tbl" | sort -k2 -nr | head -5 \
 | while read -r u m n; do printf "%-14s %10s %6s %s\n" "$(resolve_user "$u")" "$(humk "$m")" "$(awk -v r="$m" -v t="$MT" 'BEGIN{printf "%.1f",r*100/t}')" "$n"; done

echo; echo "--- MEMÓRIA POR PROGRAMA (todas as instâncias) ---"
printf "%-22s %10s %6s %s\n" PROGRAMA RSS "%MEM" INSTANCIAS
awk '{m[$7]+=$4; n[$7]++} END{for(p in m) printf "%s %d %d\n",p,m[p],n[p]}' "$W/proc.tbl" | sort -k2 -nr | head -5 \
 | while read -r p m n; do printf "%-22s %10s %6s %s\n" "$p" "$(humk "$m")" "$(awk -v r="$m" -v t="$MT" 'BEGIN{printf "%.1f",r*100/t}')" "$n"; done

SWP=$(grep -H '^VmSwap:' /proc/[0-9]*/status 2>/dev/null | awk '$2>0{split($1,p,"/"); print p[3], $2}' | sort -k2 -nr | head -5)
if [ -n "$SWP" ]; then
  echo; echo "--- QUEM ESTÁ USANDO SWAP ---"
  echo "$SWP" | while read -r pid kb; do
    row=$(grep "^$pid " "$W/proc.tbl" | head -1)
    printf "  pid=%-7s swap=%-9s usuario=%-12s programa=%s\n" "$pid" "$(humk "$kb")" "$(resolve_user "$(echo "$row" | awk '{print $2}')")" "$(echo "$row" | awk '{print $7}')"
  done
fi

OOM=$( (dmesg 2>/dev/null; cat /var/log/messages /var/log/syslog 2>/dev/null) | grep -i -E 'out of memory|oom-killer|oom_kill|killed process' | tail -5)
echo; echo "--- EVENTOS OOM (processos mortos por falta de memória) ---"
if [ -n "$OOM" ]; then echo "$OOM" | cut -c1-200; flag 2 "OOM killer já atuou neste servidor (ver eventos acima)"
else echo "Nenhum evento visível para o usuário '$ME' (dmesg/logs podem exigir root)."; fi

# ============================ PROCESSOS / I/O ================================
hr "4. PROCESSOS: ZUMBIS, TRAVADOS EM I/O (estado D)"
NPROC=$(wc -l < "$W/ps.map"); NTHR=$(awk '{s+=$4} END{print s+0}' "$W/ps.map")
echo "Processos: $NPROC | Threads: $NTHR"
NZ=$(awk '$3 ~ /^Z/' "$W/ps2.map" | wc -l)
echo "Zumbis: $NZ"
if [ "$NZ" -gt 0 ]; then
  echo "  Processos PAI que não fazem wait() dos filhos (ofensores dos zumbis):"
  awk '$3 ~ /^Z/{c[$2]++} END{for(p in c) print c[p], p}' "$W/ps2.map" | sort -nr | head -3 | while read -r c pp; do
    echo "    $c zumbi(s) -> pai pid=$pp $(ps -o user=,args= -p "$pp" 2>/dev/null | cut -c1-120)"
  done
fi
flag "$(lvl "$NZ" 10 50)" "Processos zumbis: $NZ"
echo; echo "Processos em estado D (esperando I/O ininterruptível - indica disco/NFS/storage lento):"
ND=$(awk '$3 ~ /^D/' "$W/ps2.map" | wc -l)
if [ "$ND" -gt 0 ]; then awk '$3 ~ /^D/{print "  pid="$1" ppid="$2" "$4}' "$W/ps2.map" | head -10; else echo "  Nenhum."; fi
flag "$(lvl "$ND" 3 10)" "Processos em estado D (I/O bloqueado): $ND"

# ================================ DISCO ======================================
hr "5. DISCO (resumo)"
df -hP -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null
read -r FSM FSP <<<"$(df -P -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | awk 'NR>1{u=$(NF-1)+0; if(u>=m){m=u;mp=$NF}} END{print m+0, mp}')"
read -r INM INP <<<"$(df -iP -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | awk 'NR>1 && $(NF-1) ~ /%/{u=$(NF-1)+0; if(u>=m){m=u;mp=$NF}} END{print m+0, mp}')"
flag "$(lvl "$FSM" 85 95)" "Filesystem mais cheio: ${FSM}% em ${FSP}"
flag "$(lvl "$INM" 85 95)" "Inodes mais usados: ${INM}% em ${INP}"
[ "$FSM" -ge 85 ] 2>/dev/null && echo "=> Use disk_offender_analysis.sh para achar o diretório/arquivo ofensor em ${FSP}."
RO=$(awk '$4 ~ /(^|,)ro(,|$)/ && $3 !~ /^(proc|sysfs|devtmpfs|tmpfs|cgroup|cgroup2|squashfs|iso9660|devpts|securityfs|selinuxfs|debugfs|rpc_pipefs|binfmt_misc|fusectl|autofs|mqueue|hugetlbfs|configfs|pstore|tracefs|bpf)$/ {print $2" ("$3")"}' /proc/mounts)
if [ -n "$RO" ]; then echo; echo "Filesystems montados SOMENTE LEITURA:"; echo "$RO" | sed 's/^/  /'; flag 1 "Filesystem(s) em somente-leitura: $(echo "$RO" | tr '\n' ' ')"; fi

# ============================ SERVIÇOS / REDE ================================
hr "6. SERVIÇOS FALHOS E CONEXÕES TCP"
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  FAILED=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}')
  NF=$(echo "$FAILED" | grep -c .)
  echo "Units systemd com falha: $NF"; [ "$NF" -gt 0 ] && echo "$FAILED" | head -10 | sed 's/^/  /'
  flag "$(lvl "$NF" 1 5)" "Units systemd falhas: $NF"
else
  echo "systemd não disponível (SysV/upstart) - verificação de serviços ignorada."
fi
read -r TE TW CW TL <<<"$(cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | awk '$4!="st"{c[$4]++} END{print c["01"]+0, c["06"]+0, c["08"]+0, c["0A"]+0}')"
echo "TCP: ESTABLISHED=$TE  TIME_WAIT=$TW  CLOSE_WAIT=$CW  LISTEN=$TL"
flag "$(lvl "$CW" 200 1000)" "Conexões CLOSE_WAIT: $CW (alto = aplicação não fecha sockets)"

# ============================ DIRECIONAMENTO =================================
hr "7. DIRECIONAMENTO DA TRATATIVA"
for K in cpu mem; do
  if [ "$K" = cpu ]; then F="$W/cpu.sorted"; T="CPU "; else F="$W/mem.sorted"; T="MEM "; fi
  row=$(head -1 "$F")
  [ -z "$row" ] && continue
  set -- $row; pid=$1; user=$(resolve_user "$2"); pct=$3; rss=$4
  args=$(ps -o args= -p "$pid" 2>/dev/null | head -1); app=$(app_id "$args"); [ -z "$app" ] && app=$7
  if [ "$K" = cpu ]; then
    echo "Ofensor $T: $app (pid $pid, usuário $user) - ${pct}% de 1 vCPU = $(awk -v p="$pct" -v n="$NCPU" 'BEGIN{printf "%.1f",p/n}')% da capacidade total"
    TOTP=$(awk '{s+=$3} END{printf "%.1f", s}' "$W/proc.tbl")
    echo "              (soma de todos os processos medida: ${TOTP}% de $((NCPU*100))%)"
  else
    echo "Ofensor $T: $app (pid $pid, usuário $user) - RSS $(humk "$rss") = $(awk -v r="$rss" -v t="$MT" 'BEGIN{printf "%.1f",r*100/t}')% da RAM"
  fi
  echo "   Acionar...: $(team_for_app "$app" "$user")"
  echo "   Sugestão..: $(hint_for "$K" "$app")"
done
echo
echo "Observação: usuário/dono do processo = quem executa; confirme com o time da aplicação antes de qualquer ação (kill/restart)."

# ================================ RESUMO =====================================
hr "8. RESUMO DO HEALTH CHECK"
printf '%s' "$SUMMARY"
NC=$(printf '%s' "$SUMMARY" | grep -c 'CRITICO'); NA=$(printf '%s' "$SUMMARY" | grep -c 'ATENCAO')
echo
if [ "$NC" -gt 0 ]; then echo "STATUS GERAL: CRÍTICO ($NC crítico(s), $NA atenção)"
elif [ "$NA" -gt 0 ]; then echo "STATUS GERAL: ATENÇÃO ($NA ponto(s) de atenção)"
else echo "STATUS GERAL: OK"; fi
echo "Análise concluída (somente leitura, nada foi alterado)."
EOF

# --- Execução via SSH -------------------------------------------------------
run_ssh() {
  local rcmd="bash -s -- '${INT}' '${TOPN}'"
  if command -v sshpass >/dev/null 2>&1; then
    SSHPASS="$PASS" sshpass -e ssh "${SSH_OPTS[@]}" "$USR@$HOST" "$rcmd" <<<"$REMOTE"
  else
    # fallback sem sshpass: SSH_ASKPASS (OpenSSH >= 8.4)
    local ap; ap=$(mktemp); chmod 700 "$ap"
    printf '#!/bin/sh\necho "$SSH_PW"\n' >"$ap"
    SSH_PW="$PASS" SSH_ASKPASS="$ap" SSH_ASKPASS_REQUIRE=force DISPLAY=:0 \
      setsid -w ssh "${SSH_OPTS[@]}" -o PreferredAuthentications=password,keyboard-interactive \
      "$USR@$HOST" "$rcmd" <<<"$REMOTE"
    local rc=$?; rm -f "$ap"; return $rc
  fi
}

if [ -n "$OUT" ]; then run_ssh 2>&1 | tee "$OUT"; else run_ssh 2>&1; fi

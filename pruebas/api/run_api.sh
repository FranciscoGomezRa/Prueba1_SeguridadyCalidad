#!/usr/bin/env bash
# Pruebas automatizadas de la API de Cuidarte+ (versión p2-baseline) — Prueba 2 ISY1102.
# Se ejecuta EN la EC2 contra localhost (entorno propio del grupo). Usa los usuarios semilla del dump
# (admin/medico/paciente, ver hallazgo H-20) y crea datos de prueba con prefijo "qa_".
# Requisitos: curl, jq, python3, docker (lectura de la BD). Antes: respaldo de la BD (pruebas/bd/backup_restore.sh backup).
# Uso: bash run_api.sh [URL_API]      Salida: ~/resultados/api_<fecha>.txt (detalle) y ~/resultados/api_resumen.txt
set -u
API=${1:-http://localhost:4444}
FRONT=${FRONT:-http://localhost:3333}
SRC=${SRC:-$HOME/cuidarteplus-src}
PG=${PG:-cuidarteplus-postgres-ev}
BACK=${BACK:-cuidarteplus-backend-ev}
OUT=$HOME/resultados; mkdir -p "$OUT"
TS=$(date -u +%Y%m%dT%H%M%SZ); ID=$(date -u +%H%M%S)
LOG=$OUT/api_$TS.txt; SUM=$OUT/api_resumen.txt
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0; R_CODE=; R_TIME=; R_BODY=

log()    { echo "$*" | tee -a "$LOG"; }
detail() { printf '             ↳ %s\n' "$*" >> "$LOG"; }
check() { # check ID "descripción" esperado obtenido
  local res=FALLA; [ "$3" = "$4" ] && res=PASA
  if [ $res = PASA ]; then pass=$((pass+1)); else fail=$((fail+1)); fi
  printf '%-10s | %-58s | esperado: %-12s | obtenido: %-12s | %s\n' "$1" "$2" "$3" "$4" "$res" | tee -a "$LOG"
}
info()  { printf '%-10s | %-58s | %s\n' "$1" "$2" "INFO: $3" | tee -a "$LOG"; }
req() { # req MÉTODO RUTA [TOKEN] [JSON]  → R_CODE, R_TIME (s), R_BODY (primeros 300 bytes)
  local args=(-s -o "$TMP/body" -w '%{http_code} %{time_total}' -X "$1" "$API$2")
  [ -n "${3:-}" ] && args+=(-H "Authorization: Bearer $3")
  [ -n "${4:-}" ] && args+=(-H 'Content-Type: application/json' -d "$4")
  read -r R_CODE R_TIME < <(curl "${args[@]}")
  R_BODY=$(head -c 300 "$TMP/body" | tr '\n' ' ')
}
upload() { # upload TOKEN ARCHIVO MIME EXAMEN PACIENTE → igual que req
  read -r R_CODE R_TIME < <(curl -s -o "$TMP/body" -w '%{http_code} %{time_total}' -X POST "$API/documentos" \
    -H "Authorization: Bearer $1" -F "documento=@$2;type=$3" -F "examen_medico_id=$4" -F "paciente_id=$5")
  R_BODY=$(head -c 300 "$TMP/body" | tr '\n' ' ')
}
login() { curl -s -X POST "$API/autenticacion/login" -H 'Content-Type: application/json' \
  -d "{\"nombre_usuario\":\"$1\",\"password\":\"$2\"}" | jq -r '.token // empty'; }
jwt_rol() { python3 -c 'import sys,base64,json;p=sys.argv[1].split(".")[1];p+="="*(-len(p)%4);print(json.loads(base64.urlsafe_b64decode(p)).get("rolNombre"))' "$1"; }
sql() { docker exec "$PG" sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -At -c "$0"' "$1"; }
lt() { python3 -c 'import sys;print("si" if float(sys.argv[1])<float(sys.argv[2]) else "no")' "$1" "$2"; }
pw() { echo "Qa!$(openssl rand -hex 8)Z9"; }   # contraseña de prueba aleatoria; no se registra en la salida
json_pac() { echo "{\"rut\":\"$1\",\"primer_nombre\":\"Qa\",\"apellido_paterno\":\"Prueba\",\"fecha_nacimiento\":\"1950-01-01\",\"sexo\":\"F\",\"email\":\"qa_$ID@example.test\"}"; }

log "Cuidarte+ — pruebas de API · $TS · API=$API · código $(git -C "$SRC" describe --tags --always 2>/dev/null)"
log "----------------------------------------------------------------------------------------------------------------"

# ---------- Sesiones con los usuarios semilla ----------
ADMIN=$(login admin admin); MED=$(login medico medico); PAC=$(login paciente paciente)
[ -n "$ADMIN" ] && [ -n "$MED" ] && [ -n "$PAC" ] || { log "No se pudo iniciar sesión con los usuarios semilla"; exit 1; }

# ---------- RF-1 Autenticación ----------
req POST /autenticacion/login "" '{"nombre_usuario":"admin","password":"admin"}'
check CP-F-01 "Login válido responde 200 y emite JWT" 200 "$R_CODE"
req GET /auditoria "$ADMIN"
check CP-F-01 "Login queda registrado en auditoría" si "$(jq -r 'if any(.[]; .accion|startswith("LOGIN")) then "si" else "no" end' "$TMP/body")"
req POST /autenticacion/login "" '{"nombre_usuario":"admin","password":"incorrecta"}'
check CP-F-02 "Contraseña incorrecta → 401" 401 "$R_CODE"
req POST /autenticacion/login "" '{"nombre_usuario":"","password":""}'
check CP-F-03 "Campos vacíos → 400" 400 "$R_CODE"
req POST /autenticacion/login "" '{"nombre_usuario":"ab","password":"x"}'
check CP-F-03 "Usuario de menos de 3 caracteres → 400" 400 "$R_CODE"
curl -s "$API/openapi.json" > "$TMP/openapi.json"
check CP-F-04 "Existe endpoint de logout/revocación en la API" si "$(jq -r 'if (.paths|keys|map(select(test("logout|cerrar|revoc|refresh")))|length)>0 then "si" else "no" end' "$TMP/openapi.json")"
req GET /pacientes/1 "$MED"   # el logout del frontend solo borra localStorage: el mismo token se reutiliza
check CP-F-04 "Token reutilizado tras cerrar sesión → 401" 401 "$R_CODE"

# ---------- RF-2 Usuarios y pacientes ----------
U1=qa_pac_$ID; P1=$(pw)
req POST /autenticacion/registro "" "{\"nombre_usuario\":\"$U1\",\"password\":\"$P1\",\"correo\":\"$U1@example.test\"}"
check CP-F-05 "Autorregistro → 201" 201 "$R_CODE"; U1_ID=$(jq -r '.usuario.id // empty' "$TMP/body")
T1=$(login "$U1" "$P1")
check CP-F-05 "Usuario autorregistrado recibe rol paciente" paciente "$(jwt_rol "$T1")"
req POST /autenticacion/registro "" "{\"nombre_usuario\":\"$U1\",\"password\":\"$P1\",\"correo\":\"$U1@example.test\"}"
check CP-F-06 "Usuario o correo duplicado → 400" 400 "$R_CODE"
req POST /autenticacion/registro "" "{\"nombre_usuario\":\"qa_debil_$ID\",\"password\":\"abcdef\",\"correo\":\"qa_debil_$ID@example.test\"}"
check CP-F-07 "Contraseña 'abcdef' (sin 12+complejidad) → 400" 400 "$R_CODE"
RUT_QA="5${ID}-1"
req POST /pacientes "$MED" "$(json_pac "$RUT_QA")"
check CP-F-08 "Médico crea paciente → 201" 201 "$R_CODE"; PQA=$(jq -r '.id // empty' "$TMP/body")
req POST /pacientes "$PAC" "$(json_pac "6${ID}-2")"
check CP-F-09 "Paciente intenta crear paciente → 403" 403 "$R_CODE"
req PUT "/pacientes/$PQA" "$MED" '{"telefono":"+56900000000"}'
check CP-F-10 "Médico edita paciente → 200" 200 "$R_CODE"
req GET /pacientes/2 "$MED"
check CP-F-11 "Médico ve la ficha de otro paciente (RB-3) → 200" 200 "$R_CODE"
req GET "/pacientes/buscar/rut/$RUT_QA" "$MED"
check CP-F-25 "Médico busca por RUT un paciente existente (RF-2.2) → 200" 200 "$R_CODE"
req GET "/pacientes/buscar/rut/99${ID}-9" "$MED"
check CP-F-25 "Médico busca por RUT inexistente (RF-2.2) → 404" 404 "$R_CODE"
req GET "/pacientes/buscar/rut/$RUT_QA" "$ADMIN"
check CP-F-25 "Admin busca por RUT un paciente existente (RF-2.2) → 200" 200 "$R_CODE"
req GET /usuarios "$ADMIN"; check CP-F-12 "Admin lista usuarios → 200" 200 "$R_CODE"
req GET /usuarios "$MED";   check CP-F-12 "Médico lista usuarios → 403" 403 "$R_CODE"
req GET /usuarios "$PAC";   check CP-F-12 "Paciente lista usuarios → 403" 403 "$R_CODE"
req PUT "/usuarios/$U1_ID" "$ADMIN" '{"rol_id":2}'
check CP-F-13 "Admin cambia SOLO el rol de un usuario → 200" 200 "$R_CODE"; detail "$R_BODY"
req PUT "/usuarios/$U1_ID" "$ADMIN" "{\"nombre_usuario\":\"$U1\",\"rol_id\":2}"
req GET "/usuarios/$U1_ID" "$ADMIN"
check CP-F-13 "Admin cambia rol enviando además otro campo (paciente→médico)" medico "$(jq -r '.rol_nombre' "$TMP/body")"
req PUT "/usuarios/$U1_ID" "$ADMIN" "{\"nombre_usuario\":\"$U1\",\"rol_id\":3}"   # se devuelve a paciente

# ---------- RF-3 / RF-4 Exámenes y documentos ----------
TIPO=$(curl -s "$API/tipo-examen" | jq -r '.[0].id')
req POST /examenes "$MED" "{\"tipo_examen_medico_id\":$TIPO,\"paciente_id\":1,\"diagnosis\":\"QA diagnóstico de prueba\"}"
check CP-F-15 "Médico registra examen → 201" 201 "$R_CODE"; EX=$(jq -r '.id // empty' "$TMP/body")
detail "POST /examenes tardó ${R_TIME}s"
check CP-NF-01 "POST /examenes responde en < 300 ms (NFR-PERF-1)" si "$(lt "$R_TIME" 0.3)"
req PUT "/examenes/$EX" "$MED" '{"notas":"<script>alert(\"QA-XSS\")</script>"}'
check CP-F-16 "Médico edita examen → 200" 200 "$R_CODE"
info CP-SEG-06 "Script en 'notas' almacenado sin sanear por la API" "$(jq -r 'if (.notas|test("<script>")) then "sí se guarda tal cual; verificar en la UI que React lo escape" else "saneado" end' "$TMP/body")"
printf '%%PDF-1.4\n%% QA documento de prueba\n%%%%EOF\n' > "$TMP/qa.pdf"
upload "$MED" "$TMP/qa.pdf" application/pdf "$EX" 1
check CP-F-20 "Adjuntar PDF → 201" 201 "$R_CODE"; DOC=$(jq -r '.documento.id // empty' "$TMP/body"); UP_T=$R_TIME
check CP-F-21 "Subida de documento ≤ 10 s" si "$(lt "$UP_T" 10)"; detail "subida ${UP_T}s"
cp "$TMP/qa.pdf" "$TMP/qa.docx"
upload "$MED" "$TMP/qa.docx" application/vnd.openxmlformats-officedocument.wordprocessingml.document "$EX" 1
check CP-F-20 "Adjuntar DOC/DOCX (exigido por RF-4.3) → 201" 201 "$R_CODE"; detail "$R_BODY"
upload "$MED" "$TMP/qa.pdf" application/pdf "$EX" 1
check CP-F-20 "Segundo documento al mismo examen (ERS v2.0 §2.2, múltiples) → 201" 201 "$R_CODE"; detail "$R_BODY"
read -r R_CODE R_TIME < <(curl -s -o "$TMP/body" -w '%{http_code} %{time_total}' -X POST "$API/documentos" -H "Authorization: Bearer $MED" \
  -F "documento=@$TMP/qa.pdf;type=application/pdf" -F "documento=@$TMP/qa.pdf;type=application/pdf" -F "examen_medico_id=$EX" -F "paciente_id=1")
R_BODY=$(head -c 300 "$TMP/body" | tr '\n' ' ')
check CP-F-20 "Dos archivos en UNA petición (ERS v2.0 §2.2, múltiples) → 201" 201 "$R_CODE"; detail "$R_BODY"
printf 'MZ\x90\x00 QA: archivo con cabecera de ejecutable, no ejecutable\n' > "$TMP/falso.pdf"
upload "$MED" "$TMP/falso.pdf" application/pdf "$EX" 1
check CP-SEG-15 "Archivo con cabecera MZ renombrado a .pdf → rechazo 400" 400 "$R_CODE"
req GET "/documentos/$DOC" "$PAC"
check CP-F-19 "Paciente descarga su documento → 200" 200 "$R_CODE"
check CP-F-21 "Descarga de documento ≤ 10 s" si "$(lt "$R_TIME" 10)"; detail "descarga ${R_TIME}s"
req GET /examenes "$PAC"
check CP-F-18 "Paciente lista solo sus exámenes (todos paciente_id=1)" si "$(jq -r 'if (length>0 and all(.[]; (.paciente_id|tostring)=="1")) then "si" else "no" end' "$TMP/body")"
req GET /examenes/paciente/2 "$MED"
check CP-F-23 "Médico ve exámenes de cualquier paciente (RB-3) → 200" 200 "$R_CODE"

# ---------- Control de acceso entre pacientes (IDOR) ----------
req POST /examenes "$MED" "{\"tipo_examen_medico_id\":$TIPO,\"paciente_id\":2,\"diagnosis\":\"QA examen paciente 2\"}"; EX2=$(jq -r '.id // empty' "$TMP/body")
upload "$MED" "$TMP/qa.pdf" application/pdf "$EX2" 2; DOC2=$(jq -r '.documento.id // empty' "$TMP/body")
req GET /pacientes/2 "$PAC";             check CP-SEG-13 "Paciente ve ficha de otro paciente → 403" 403 "$R_CODE"
req GET /examenes/paciente/2 "$PAC";     check CP-SEG-13 "Paciente ve exámenes de otro paciente → 403" 403 "$R_CODE"
req GET "/documentos/$DOC2" "$PAC";      check CP-SEG-13 "Paciente descarga documento de otro → 403" 403 "$R_CODE"

# ---------- RF-5 Auditoría ----------
req GET /auditoria "$ADMIN"; cp "$TMP/body" "$TMP/audit.json"
for a in PACIENTES_CREAR EXAMENES_CREAR EXAMENES_ACTUALIZAR DOCUMENTOS_CREAR; do
  check CP-F-22 "Auditoría registra $a" si "$(jq -r --arg a "$a" 'if any(.[]; .accion|startswith($a)) then "si" else "no" end' "$TMP/audit.json")"
done
check CP-F-22 "Auditoría registra la descarga de documentos" si "$(jq -r 'if any(.[]; .accion|test("DESCARG";"i")) then "si" else "no" end' "$TMP/audit.json")"

# ---------- RF-3.3 Eliminación (lógica, por el médico) ----------
req DELETE "/examenes/$EX" "$MED"
check CP-F-17 "Médico elimina examen (RF-3.3) → 200" 200 "$R_CODE"
req DELETE "/examenes/$EX" "$ADMIN"
check CP-F-17 "Admin elimina examen → 200" 200 "$R_CODE"
check CP-F-17 "Examen conservado en BD tras eliminar (borrado lógico)" 1 "$(sql "select count(*) from examen_medico where id=$EX")"
check CP-F-17 "Documentos del examen conservados (no en cascada)" 1 "$(sql "select count(*) from documentos_examen where examen_medico_id=$EX")"

# ---------- RF-2.7 Eliminar usuario ----------
U2=qa_del_$ID
req POST /autenticacion/registro "" "{\"nombre_usuario\":\"$U2\",\"password\":\"$(pw)\",\"correo\":\"$U2@example.test\"}"; U2_ID=$(jq -r '.usuario.id // empty' "$TMP/body")
req DELETE "/usuarios/$U2_ID" "$ADMIN"
check CP-F-14 "Admin elimina usuario → 200" 200 "$R_CODE"; detail "$R_BODY"
check CP-F-14 "Usuario eliminado de la BD" 0 "$(sql "select count(*) from usuarios where id=$U2_ID")"

# ---------- Seguridad: control de acceso ----------
U3=qa_del2_$ID
req POST /autenticacion/registro "" "{\"nombre_usuario\":\"$U3\",\"password\":\"$(pw)\",\"correo\":\"$U3@example.test\"}"; U3_ID=$(jq -r '.usuario.id // empty' "$TMP/body")
req DELETE "/usuarios/$U3_ID"
check CP-SEG-03 "DELETE /usuarios/:id SIN token → 401" 401 "$R_CODE"
req POST /roles "" "{\"nombre\":\"qa_rol_$ID\"}"
check CP-SEG-03 "POST /roles SIN token → 401" 401 "$R_CODE"; ROL=$(jq -r '.id // empty' "$TMP/body")
req DELETE "/roles/$ROL"
check CP-SEG-03 "DELETE /roles/:id SIN token → 401" 401 "$R_CODE"
req GET /pacientes/buscar/rut/16789456-K
check CP-SEG-04 "Ficha por RUT SIN token (RF-2.2 solo médico/admin) → 401" 401 "$R_CODE"; detail "$(jq -c '{rut,primer_nombre,apellido_paterno,alergias,enfermedades_cronicas}' "$TMP/body" 2>/dev/null)"
req GET /pacientes/buscar/rut/16789456-K "$PAC"
check CP-SEG-04 "Ficha por RUT con token de paciente (RF-2.2) → 403" 403 "$R_CODE"
check CP-SEG-04 "Endpoint de búsqueda por RUT documentado en Swagger" si "$(jq -r 'if (.paths|keys|map(select(test("rut")))|length)>0 then "si" else "no" end' "$TMP/openapi.json")"
req PUT /usuarios/2 "$MED" '{"nombre_usuario":"medico","rol_id":1}'   # con un campo extra pasa la validación
check CP-SEG-12 "Médico se asigna a sí mismo rol admin → 403" 403 "$R_CODE"
req GET /usuarios "$MED"
check CP-SEG-12 "Después, el médico NO puede listar usuarios (solo admin)" 403 "$R_CODE"
req PUT /usuarios/2 "$ADMIN" '{"nombre_usuario":"medico","rol_id":2}'   # se devuelve a médico
U4=qa_adm_$ID
req POST /usuarios "$PAC" "{\"nombre_usuario\":\"$U4\",\"contrasena_hash\":\"$(pw)\",\"correo\":\"$U4@example.test\",\"rol_id\":1}"
check CP-SEG-20 "Paciente crea usuario con rol admin → 403" 403 "$R_CODE"
detail "rol del usuario creado: $(sql "select r.nombre from usuario_roles ur join roles r on r.id=ur.rol_id join usuarios u on u.id=ur.usuario_id where u.nombre_usuario='$U4'")"
req PUT /pacientes/1 "$PAC" '{"alergias":"QA-modificado-por-el-paciente"}'
check CP-SEG-21 "Paciente modifica su ficha clínica (RB-1 solo lectura) → 403" 403 "$R_CODE"
U5=qa_toma_$ID; P5=$(pw)
req POST /autenticacion/registro "" "{\"nombre_usuario\":\"$U5\",\"password\":\"$P5\",\"correo\":\"$U5@example.test\",\"rut\":\"17543219-2\"}"
detail "registro con RUT de la paciente 20 (ficticia) → $R_CODE"
req GET /pacientes/20 "$(login "$U5" "$P5")"
check CP-SEG-19 "Cuenta nueva con RUT ajeno accede a esa ficha → 403" 403 "$R_CODE"
req POST /auditoria "$PAC" '{"accion":"QA-REGISTRO-FALSO","detalles":"insertado por un paciente"}'
check CP-SEG-14 "Paciente inserta registro arbitrario en auditoría → 403" 403 "$R_CODE"

# CP-SEG-24 Matriz de roles (RB-1..3, NFR-SEG-4): admin (A) / médico (M) / paciente (P) / anónimo (N) × recurso × método.
# Fila: método | ruta | roles permitidos | celdas ya cubiertas por otro CP | cuerpo. Permitido = ni 401 ni 403; el resto: 401 (N) o 403.
# DELETE/PUT usan id 999999 (inexistente): si la ruta no está protegida responde 404 y la celda FALLA, sin destruir datos.
declare -A TK=([A]=$ADMIN [M]=$MED [P]=$PAC [N]=) RN=([A]=admin [M]=médico [P]=paciente [N]=anónimo) RK=([A]=1 [M]=2 [P]=3 [N]=4)
mbody() { case $1 in # mbody TIPO ROL
  usr) echo "{\"nombre_usuario\":\"qa_m$2_$ID\",\"contrasena_hash\":\"$(pw)\",\"correo\":\"qa_m$2_$ID@example.test\",\"rol_id\":3}";;
  uput) echo '{"correo":"qa_matriz@example.test"}';;
  pac) json_pac "8$ID-${RK[$2]}" | jq -c --arg e "qa_m$2_$ID@example.test" '.email=$e';;
  pput) echo '{"telefono":"+56911111111"}';;
  exa) echo "{\"tipo_examen_medico_id\":$TIPO,\"paciente_id\":2,\"diagnosis\":\"QA matriz de roles\"}";;
  eput) echo '{"notas":"QA matriz"}';;
  aud) echo "{\"accion\":\"QA-MATRIZ-$2\",\"detalles\":\"matriz de roles\"}";;
  rol) echo "{\"nombre\":\"qa_mr_$2_$ID\"}";;
  *) echo "";; esac; }
while IFS='|' read -r met path ok cov kind; do
  for r in A M P N; do
    case $cov in *$r*) continue;; esac
    if [ "$kind" = doc ]; then upload "${TK[$r]}" "$TMP/qa.pdf" application/pdf "$EX2" 2; else req "$met" "$path" "${TK[$r]}" "$(mbody "$kind" $r)"; fi
    case $ok in *$r*) esp=permitido;; *) [ $r = N ] && esp=401 || esp=403;; esac
    case $R_CODE in 401|403) obt=$R_CODE;; *) obt=permitido;; esac
    check CP-SEG-24 "Matriz: ${RN[$r]} × $met $path" "$esp" "$obt"; detail "HTTP $R_CODE $R_BODY"
  done
done <<EOF
GET|/usuarios|A|AMP|
POST|/usuarios|A|P|usr
PUT|/usuarios/999999|A||uput
DELETE|/usuarios/999999|A|N|
GET|/pacientes|AM||
POST|/pacientes|AM|P|pac
PUT|/pacientes/999999|AM|P|pput
DELETE|/pacientes/999999|A||
GET|/examenes|AMP|P|
POST|/examenes|AM|M|exa
PUT|/examenes/999999|AM||eput
DELETE|/examenes/999999|AM|AM|
GET|/documentos/$DOC|AMP|P|
POST|/documentos|AM|M|doc
DELETE|/documentos/999999|A||
GET|/auditoria|A|A|
POST|/auditoria|A|P|aud
GET|/roles|A||
POST|/roles|A|N|rol
PUT|/roles/999999|A||rol
DELETE|/roles/999999|A|N|
EOF

# ---------- Seguridad: sesión, errores, configuración ----------
req POST /autenticacion/login "" "{\"nombre_usuario\":\"admin' OR '1'='1\",\"password\":\"x' OR '1'='1\"}"
check CP-SEG-05 "Inyección SQL en login → 401" 401 "$R_CODE"
req GET "/pacientes/1%20OR%201%3D1" "$MED"
check CP-SEG-05 "Inyección en parámetro de ruta no devuelve datos" no-200 "$([ "$R_CODE" = 200 ] && echo 200 || echo no-200)"
req GET /pacientes/abc "$MED"; detail "GET /pacientes/abc → $R_CODE $R_BODY"
check CP-SEG-08 "Error interno NO expone detalle de la BD al cliente" no "$(grep -qiE 'invalid input|syntax|bigint|pg|sql' "$TMP/body" && echo si || echo no)"
codes=""; for i in $(seq 1 30); do req POST /autenticacion/login "" "{\"nombre_usuario\":\"$U1\",\"password\":\"mala$i\"}"; codes="$codes $R_CODE"; done
check CP-SEG-11 "30 intentos fallidos seguidos → bloqueo o 429" si "$(echo "$codes" | grep -qE '429|423|403' && echo si || echo no)"
check CP-SEG-11 "Tras 30 intentos la cuenta sigue aceptando login" no "$([ -n "$(login "$U1" "$P1")" ] && echo si || echo no)"
hdr=$(curl -s -D - -o /dev/null -X OPTIONS "$API/pacientes" -H 'Origin: http://atacante.example' -H 'Access-Control-Request-Method: GET' | tr -d '\r' | awk -F': ' 'tolower($1)=="access-control-allow-origin"{print $2}')
check CP-SEG-02 "CORS rechaza origen no autorizado" restringido "$([ "$hdr" = "*" ] && echo '*' || echo "${hdr:-restringido}")"
check CP-SEG-02 "API disponible por HTTPS (TLS)" https "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "https://localhost:4444/" | grep -qv '^000$' && echo https || echo solo-http)"
for u in "$API/" "$FRONT/"; do
  n=$(curl -s -D - -o /dev/null "$u" | tr -d '\r' | grep -ciE '^(x-frame-options|content-security-policy|x-content-type-options|strict-transport-security):')
  check CP-SEG-07 "Cabeceras de seguridad en ${u#http://localhost}" 4/4 "$n/4"
done
req GET /docs/; check CP-SEG-16 "Swagger /docs SIN token → 401" 401 "$R_CODE"
req GET /openapi.json; check CP-SEG-16 "/openapi.json SIN token → 401" 401 "$R_CODE"
docker exec "$BACK" sh -c 'echo "QA archivo de prueba CP-SEG-17" > /app/uploads/documentos/qa_cp_seg_17.txt'
req GET /files/documentos/qa_cp_seg_17.txt
check CP-SEG-17 "Archivo en /files/documentos SIN token → 401" 401 "$R_CODE"
docker exec "$BACK" rm -f /app/uploads/documentos/qa_cp_seg_17.txt
n=$(grep -cE 'JWT_SECRET: `[0-9a-f]{32,}`' "$SRC/README.md")
check CP-SEG-09 "README sin secreto JWT publicado" 0 "$n"
n=$(grep -rlE "JWT_SECRET \|\| ['\"]inseguro['\"]" "$SRC/BACKEND/src" | wc -l)
check CP-SEG-09 "Archivos con secreto JWT por defecto ('inseguro')" 0 "$n"
check CP-SEG-09 "Clave de BD por defecto en db.js" 0 "$(grep -c 'postgres://postgres:' "$SRC/BACKEND/src/db.js")"
check CP-F-24 "El repo incluye colección de pruebas de la API" si "$(find "$SRC" -path '*/node_modules' -prune -o \( -iname '*postman*' -o -iname '*.collection.json' \) -print | grep -q . && echo si || echo no)"

log "----------------------------------------------------------------------------------------------------------------"
log "Total verificaciones: $((pass+fail)) · PASA: $pass · FALLA: $fail · datos de prueba con sufijo $ID"
{ echo "Cuidarte+ — resumen de pruebas de API · $TS (UTC)"; echo "Detalle: $LOG"; echo
  grep -E '\| (PASA|FALLA)$|INFO:' "$LOG"; echo; tail -n1 "$LOG"; } > "$SUM"

#!/usr/bin/env bash
set -euo pipefail

# Subset de columnas por índice, preservando el separador original
# y manteniendo (si existe) la primera línea sin separadores tal cual.
#
# Uso:
#   scripts/subset_buoy_columns.sh <input.csv> <lista_columnas> [output.csv]
# Ejemplos:
#   scripts/subset_buoy_columns.sh datos.csv "1,19,20,21"
#   scripts/subset_buoy_columns.sh datos.csv "1 19 20 21" salida.csv

if [[ ${1:-} == "" || ${2:-} == "" ]]; then
  echo "Uso: $0 <input.csv> <lista_columnas> [output.csv]" >&2
  exit 1
fi

in="$1"
cols_spec="$2"
if [[ ! -f "$in" ]]; then
  echo "Error: no existe el fichero '$in'" >&2
  exit 1
fi

out="${3:-${in%.csv}_subset.csv}"

awk -v COLS="$cols_spec" '
  BEGIN {
    FS="[\t;,]"; OFS=","; delim_set=0; printed_first_no_sep=0;
    # Parse column list (permite comas y espacios)
    nraw = split(COLS, tmp, /[ ,]+/);
    ncols=0;
    for (i=1; i<=nraw; i++) {
      if (tmp[i] ~ /^[0-9]+$/) { ncols++; cols[ncols] = tmp[i] + 0 }
    }
    if (ncols==0) {
      print "Error: lista de columnas vac\303\255a o inv\303\241lida" > "/dev/stderr";
      exit 2
    }
  }

  function choose_delim(line,   ct,cs,cc, best){
    # Cuenta posibles separadores en la l\303\255nea y elige el dominante
    ct = split(line, a, "\t") - 1;
    cs = split(line, a, ";") - 1;
    cc = split(line, a, ",") - 1;
    if (ct<=0 && cs<=0 && cc<=0) return "";
    if (ct>=cs && ct>=cc) return "\t";
    else if (cs>=ct && cs>=cc) return ";";
    else return ",";
  }

  function print_selected(nc, arr,    j, out) {
    out="";
    for (j=1; j<=nc; j++) {
      if (j==1) out = $(arr[j]); else out = out OFS $(arr[j]);
    }
    print out;
  }

  {
    # Preserva BOM si aparece (no afecta a campos)
    if (NR==1) {
      sub(/^\xEF\xBB\xBF/, "", $0);
    }

    if (!delim_set) {
      cand = choose_delim($0);
      if (cand == "") {
        # L\303\255nea sin separadores (p.ej. \"Valor nulo: ...\"): si es la primera, la imprimimos tal cual
        if (NR==1 && !printed_first_no_sep) { print $0; printed_first_no_sep=1 }
        next
      }
      FS=cand; OFS=cand; delim_set=1
      # Continua con la misma l\303\255nea ya que es cabecera/datos con separadores
    }

    # Procesa l\303\255neas con separador detectado
    # Asegura que solo trabajamos con la l\303\255nea si contiene el separador elegido
    if (index($0, OFS)>0) {
      print_selected(ncols, cols)
    }
  }
' "$in" > "$out"

echo "Generado: $out"

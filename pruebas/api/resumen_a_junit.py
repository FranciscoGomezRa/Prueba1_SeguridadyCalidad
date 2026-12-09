"""Convierte el resumen de run_api.sh a JUnit XML para que Jenkins grafique la tendencia de pruebas.
Uso: python3 resumen_a_junit.py api_resumen.txt > api-junit.xml
Cada línea "ID | descripción | esperado: X | obtenido: Y | PASA/FALLA" es un caso; las INFO se omiten."""
import re, sys
from xml.sax.saxutils import escape, quoteattr

LINEA = re.compile(r'^(\S+)\s*\|\s*(.+?)\s*\|\s*esperado:\s*(.*?)\s*\|\s*obtenido:\s*(.*?)\s*\|\s*(PASA|FALLA)$')


def convertir(texto):
    casos = [m.groups() for m in map(LINEA.match, texto.splitlines()) if m]
    fallas = sum(r == 'FALLA' for *_, r in casos)
    out = [f'<testsuite name="API Cuidarte+" tests="{len(casos)}" failures="{fallas}">']
    for cid, desc, esp, obt, res in casos:
        out.append(f'  <testcase classname={quoteattr(cid)} name={quoteattr(desc)}>')
        if res == 'FALLA':
            out.append(f'    <failure message={quoteattr(f"esperado {esp}, obtenido {obt}")}/>')
        out.append('  </testcase>')
    out.append('</testsuite>')
    return '\n'.join(out), len(casos), fallas


if __name__ == '__main__':
    if sys.argv[1:] == ['--test']:
        xml, n, f = convertir('CP-F-01    | Login válido → 200 | esperado: 200 | obtenido: 200 | PASA\n'
                              'CP-F-07    | Clave <débil> | esperado: 400 | obtenido: 201 | FALLA\n'
                              'CP-SEG-06  | XSS | INFO: algo\n')
        assert (n, f) == (2, 1) and 'esperado 400, obtenido 201' in xml and '&lt;débil&gt;' in xml, xml
        print('ok')
    else:
        print(convertir(open(sys.argv[1], encoding='utf-8').read())[0])

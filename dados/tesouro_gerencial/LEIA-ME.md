# Planos Internos (PI) vindos do Tesouro Gerencial

O Portal da Transparência não publica o Plano Interno das notas de empenho. Para o painel
mostrar o PI, exporte do Tesouro Gerencial um relatório com uma linha por nota de empenho
e salve aqui, em **CSV** (separador `;` ou `,`), com qualquer nome terminado em `.csv`.

Colunas reconhecidas (o nome pode variar um pouco; maiúsculas e acentos não importam):

| Conteúdo | Exemplos de nome de coluna |
|---|---|
| Nota de empenho (obrigatória) | `Nota de Empenho`, `NE`, `NE CCor`, `Documento` |
| Código do PI (obrigatória) | `PI`, `Plano Interno`, `PI Código` |
| Descrição do PI (opcional) | `PI Nome`, `Plano Interno Descrição` |
| UG emitente (opcional) | `UG Emitente`, `UG Executora`, `Unidade Gestora` |

A nota pode vir no formato completo (`240101000012026NE000123`) ou resumido (`2026NE000123`).
No formato resumido, inclua a coluna da UG para evitar ambiguidade.

Depois de subir o arquivo, o PI aparece no painel na próxima atualização, e você pode criar regras
por PI em `config/empenhos_regras.csv` (coluna `pi`).

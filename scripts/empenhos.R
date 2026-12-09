#!/usr/bin/env Rscript
# =============================================================================
# Piloto: notas de empenho das frentes Supercomputadores (Rotas 1 e 2),
# IDEIA Terra Brasil e INSPIRE.
#
# 1. Baixa da API do Portal da Transparência (CGU), para cada favorecido de
#    config/empenhos_favorecidos.csv e cada exercício, os documentos de
#    empenho (fase 1), liquidação (fase 2) e pagamento (fase 3).
# 2. Liga liquidações e pagamentos às notas de empenho (empenhos-impactados).
# 3. Acrescenta o Plano Interno (PI) a partir dos CSVs exportados do Tesouro
#    Gerencial em dados/tesouro_gerencial/ (o Portal não publica o PI).
# 4. Classifica cada NE nas frentes de config/empenhos_frentes.csv pelas regras
#    de config/empenhos_regras.csv e pelos ajustes de config/empenhos_manuais.csv.
# 5. Grava site/dados/empenhos.json.
#
# Variáveis de ambiente:
#   PORTAL_API_KEY        chave da API de dados do Portal da Transparência (obrigatória)
#   PAINEL_RAIZ           pasta raiz do repositório (padrão: diretório atual)
#   PAINEL_HOJE           data de referência AAAA-MM-DD (testes)
#   EMPENHOS_ANOS         exercícios, separados por vírgula (padrão: ano anterior e corrente)
#   PORTAL_API_BASE       endereço da API (testes)
#   PORTAL_API_PAUSA      segundos entre chamadas (padrão 0.75; limite da CGU ~90/min)
# =============================================================================

suppressPackageStartupMessages({ library(jsonlite); library(data.table); library(curl) })

if (!l10n_info()$`UTF-8`) for (loc in c("C.UTF-8", "en_US.UTF-8", "pt_BR.UTF-8"))
  if (nzchar(suppressWarnings(Sys.setlocale("LC_CTYPE", loc)))) break

RAIZ  <- normalizePath(Sys.getenv("PAINEL_RAIZ", "."), mustWork = TRUE)
p     <- function(...) file.path(RAIZ, ...)
msg   <- function(...) cat(format(Sys.time(), "%H:%M:%S"), sprintf(...), "\n")
HOJE  <- as.Date(Sys.getenv("PAINEL_HOJE", as.character(Sys.Date())))
ANO   <- as.integer(format(HOJE, "%Y"))
ANOS  <- {
  a <- trimws(strsplit(Sys.getenv("EMPENHOS_ANOS", ""), ",")[[1]])
  a <- suppressWarnings(as.integer(a[a != ""]))
  if (length(a)) sort(a) else c(ANO - 1L, ANO)
}
API   <- Sys.getenv("PORTAL_API_BASE", "https://api.portaldatransparencia.gov.br/api-de-dados")
CHAVE <- Sys.getenv("PORTAL_API_KEY", "")
PAUSA <- as.numeric(Sys.getenv("PORTAL_API_PAUSA", "0.75"))
FASES <- c(`1` = "empenho", `2` = "liquidacao", `3` = "pagamento")

dir.create(p("site", "dados"), recursive = TRUE, showWarnings = FALSE)
dir.create(p("dados", "empenhos"), recursive = TRUE, showWarnings = FALSE)
avisos <- character(0)
aviso  <- function(...) { t <- sprintf(...); msg("AVISO: %s", t); avisos <<- c(avisos, t) }

# ------------------------------------------------------------------ utilidades --
ACENTOS <- "áàâãäéèêëíìîïóòôõöúùûüçñ"
norm_txt <- function(x) {
  x <- ifelse(is.na(x), "", enc2utf8(as.character(x)))
  gsub("\\s+", " ", chartr(ACENTOS, "aaaaaeeeeiiiiooooouuuucn", tolower(x)))
}
so_digitos <- function(x) gsub("\\D", "", ifelse(is.na(x), "", as.character(x)))
num_br <- function(x) {
  if (is.numeric(x)) return(x)
  x <- trimws(as.character(x)); x[is.na(x)] <- "0"
  v <- ifelse(grepl(",", x, fixed = TRUE), gsub(",", ".", gsub(".", "", x, fixed = TRUE), fixed = TRUE), x)
  v <- suppressWarnings(as.numeric(gsub("[^0-9.-]", "", v))); v[is.na(v)] <- 0; v
}
codigo <- function(x) {                      # "212H - Manutenção..." -> "212H"
  x <- trimws(ifelse(is.na(x), "", as.character(x)))
  toupper(sub("^([0-9A-Za-z]+)\\s*[-–].*$", "\\1", x))
}
resumido <- function(x) {                    # extrai "2026NE000123"
  m <- regmatches(toupper(x), regexpr("\\d{4}NE\\d{6}", toupper(x)))
  out <- rep(NA_character_, length(x)); out[grepl("\\d{4}NE\\d{6}", toupper(x))] <- m; out
}
chave_ne <- function(doc, ug = NULL) {      # chave = UG (6) + "2026NE000123"
  r <- resumido(doc)
  u <- ifelse(nchar(so_digitos(substr(doc, 1, 6))) == 6 & grepl("^\\d{11}\\d{4}NE", doc), substr(doc, 1, 6), NA)
  if (!is.null(ug)) u[is.na(u)] <- so_digitos(ug)[is.na(u)]
  ifelse(is.na(r), NA, paste0(ifelse(is.na(u), "", u), r))
}
ler_config <- function(nome) {
  f <- p("config", nome)
  if (!file.exists(f)) return(data.table())
  d <- fread(f, colClasses = "character", encoding = "UTF-8", na.strings = NULL, fill = TRUE)
  for (c in names(d)) d[[c]] <- trimws(d[[c]])
  d
}
data_iso <- function(x) {
  x <- as.character(x)
  out <- as.Date(x, "%d/%m/%Y"); i <- is.na(out); out[i] <- as.Date(substr(x[i], 1, 10)); out
}

# ---------------------------------------------------------------------- API --
chamadas <- 0L
api <- function(caminho, ...) {
  q <- list(...); q <- q[!vapply(q, is.null, TRUE)]
  url <- paste0(API, caminho, if (length(q)) paste0("?", paste(names(q), vapply(q, function(v) curl_escape(as.character(v)), ""), sep = "=", collapse = "&")) else "")
  for (t in 1:4) {
    Sys.sleep(PAUSA)
    h <- new_handle(); handle_setheaders(h, `chave-api-dados` = CHAVE, Accept = "application/json")
    handle_setopt(h, timeout = 60)
    r <- tryCatch(curl_fetch_memory(url, handle = h), error = function(e) e)
    chamadas <<- chamadas + 1L
    if (inherits(r, "error")) { msg("   erro de rede (%s); nova tentativa", conditionMessage(r)); Sys.sleep(5 * t); next }
    if (r$status_code == 429) { msg("   limite de chamadas atingido; aguardando 60 s"); Sys.sleep(60); next }
    if (r$status_code %in% c(401, 403)) stop("A API recusou a chave (HTTP ", r$status_code, "). Confira o segredo PORTAL_TRANSPARENCIA_API_KEY.")
    if (r$status_code >= 500) { Sys.sleep(5 * t); next }
    if (r$status_code != 200) { msg("   HTTP %d em %s", r$status_code, caminho); return(NULL) }
    txt <- rawToChar(r$content); Encoding(txt) <- "UTF-8"
    if (!nzchar(trimws(txt))) return(list())
    return(fromJSON(txt, simplifyVector = TRUE))
  }
  NULL
}
paginar <- function(caminho, ..., max_paginas = 200) {
  out <- list()
  for (pg in seq_len(max_paginas)) {
    r <- api(caminho, ..., pagina = pg)
    if (is.null(r) || !length(r) || (is.data.frame(r) && !nrow(r))) break
    out[[pg]] <- as.data.table(r)
  }
  rbindlist(out, fill = TRUE)
}

# ------------------------------------------------------------------ config --
frentes     <- ler_config("empenhos_frentes.csv")
favorecidos <- ler_config("empenhos_favorecidos.csv")
regras      <- ler_config("empenhos_regras.csv")
manuais     <- ler_config("empenhos_manuais.csv")
favorecidos[, cnpj := so_digitos(cnpj)]
if (nrow(regras)) regras[, favorecido := so_digitos(favorecido)]

saida <- function(status, extra = list()) {
  j <- c(list(meta = list(gerado_em = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"), data_referencia = as.character(HOJE),
                          anos = I(ANOS), status = status, avisos = I(unique(avisos)), chamadas_api = chamadas,
                          simulado = Sys.getenv("PAINEL_SIMULADO", "0") == "1"),
              frentes = frentes, favorecidos = favorecidos), extra)
  writeLines(toJSON(j, auto_unbox = TRUE, null = "null", na = "null", dataframe = "rows", digits = NA),
             p("site", "dados", "empenhos.json"), useBytes = TRUE)
}

if (!nzchar(CHAVE)) {
  aviso("Chave da API do Portal da Transparência não configurada (segredo PORTAL_TRANSPARENCIA_API_KEY).")
  saida("sem_chave"); quit(save = "no", status = 0)
}

# ---------------------------------------------------------------- coleta --
cache_imp_f <- p("dados", "empenhos", "impactados.csv")   # liquidações/pagamentos já ligados (imutáveis)
cache_imp <- if (file.exists(cache_imp_f)) fread(cache_imp_f, colClasses = "character") else data.table()
docs <- list()
for (cnpj in favorecidos$cnpj) for (a in ANOS) for (f in names(FASES)) {
  d <- paginar("/despesas/documentos-por-favorecido", codigoPessoa = cnpj, fase = f, ano = a)
  msg("%s | %d | %-10s: %d documentos", cnpj, a, FASES[[f]], nrow(d))
  if (nrow(d)) { d[, `:=`(fase_n = as.integer(f), ano_consulta = a, cnpj_consulta = cnpj)]; docs[[length(docs) + 1]] <- d }
}
docs <- rbindlist(docs, fill = TRUE)
if (!nrow(docs)) {
  aviso("Nenhum documento encontrado para os favorecidos monitorados em %s.", paste(ANOS, collapse = ", "))
  saida("vazio"); quit(save = "no", status = 0)
}
col <- function(d, nm) if (nm %in% names(d)) as.character(d[[nm]]) else rep(NA_character_, nrow(d))
docs <- data.table(
  documento = col(docs, "documento"), resumido = col(docs, "documentoResumido"), data = data_iso(col(docs, "data")),
  fase = docs$fase_n, especie = col(docs, "especie"), observacao = col(docs, "observacao"),
  ug = so_digitos(col(docs, "codigoUg")), ug_nome = col(docs, "ug"), uo = so_digitos(col(docs, "codigoUo")), uo_nome = col(docs, "uo"),
  orgao = col(docs, "orgao"), acao_txt = col(docs, "acao"), po_txt = col(docs, "planoOrcamentario"),
  elemento = col(docs, "elemento"), modalidade = col(docs, "modalidade"), processo = col(docs, "numeroProcesso"),
  favorecido = so_digitos(col(docs, "codigoFavorecido")), favorecido_nome = col(docs, "nomeFavorecido"),
  valor = num_br(col(docs, "valor")), cnpj_consulta = docs$cnpj_consulta)
docs[is.na(favorecido) | favorecido == "", favorecido := cnpj_consulta]
docs[, `:=`(acao = codigo(acao_txt), po = codigo(po_txt))]
docs <- unique(docs, by = c("documento", "fase"))
docs[, chave := chave_ne(documento, ug)]

# anulação de empenho reduz o valor
ne <- docs[fase == 1]
ne[grepl("anula", norm_txt(especie)), valor := -abs(valor)]
msg("Notas de empenho: %d documentos (%d originais)", nrow(ne), sum(!grepl("anula|refor", norm_txt(ne$especie))))

# liquidações e pagamentos -> NEs impactadas
lp <- docs[fase %in% 2:3]
novos <- lp[!documento %in% cache_imp$documento]
if (nrow(novos)) msg("Ligando %d liquidações/pagamentos às notas de empenho...", nrow(novos))
imp_novos <- rbindlist(lapply(seq_len(nrow(novos)), function(i) {
  x <- novos[i]
  r <- paginar("/despesas/empenhos-impactados", codigoDocumento = x$documento, fase = x$fase, max_paginas = 20)
  if (!nrow(r)) return(data.table(documento = x$documento, fase = as.character(x$fase), empenho = NA_character_,
                                  liquidado = "0", pago = "0", rp_pago = "0"))
  data.table(documento = x$documento, fase = as.character(x$fase), empenho = col(r, "empenho"),
             liquidado = col(r, "valorLiquidado"), pago = col(r, "valorPago"), rp_pago = col(r, "valorRestoPago"))
}), fill = TRUE)
imp <- rbind(cache_imp, imp_novos, fill = TRUE)
if (nrow(imp_novos)) fwrite(imp, cache_imp_f)
if (!nrow(imp)) imp <- data.table(documento = character(), fase = character(), empenho = character(),
                                  liquidado = character(), pago = character(), rp_pago = character())
imp <- merge(imp, lp[, .(documento, ug, data_doc = data)], by = "documento", all.x = FALSE)
imp[, `:=`(chave = chave_ne(empenho, ug), liquidado = num_br(liquidado), pago = num_br(pago), rp_pago = num_br(rp_pago))]
imp[, mes := format(data_doc, "%Y-%m")]

agg_imp <- imp[!is.na(chave), .(liquidado = sum(liquidado), pago = sum(pago + rp_pago)), by = chave]

# ------------------------------------------------------- PI (Tesouro Gerencial) --
pis <- data.table()
arqs_tg <- list.files(p("dados", "tesouro_gerencial"), "\\.csv$", full.names = TRUE, ignore.case = TRUE)
for (f in arqs_tg) {
  linha1 <- readLines(f, n = 1, warn = FALSE)
  enc <- if (validUTF8(linha1)) "UTF-8" else "Latin-1"
  sep <- if (lengths(regmatches(linha1, gregexpr(";", linha1))) >= lengths(regmatches(linha1, gregexpr(",", linha1)))) ";" else ","
  d <- tryCatch(fread(f, sep = sep, encoding = enc, colClasses = "character", fill = TRUE), error = function(e) NULL)
  if (is.null(d) || !nrow(d)) { aviso("Não consegui ler %s.", basename(f)); next }
  nn <- norm_txt(if (enc == "Latin-1") iconv(names(d), "latin1", "UTF-8") else names(d))
  achar <- function(rx, excl = NULL) { i <- which(grepl(rx, nn) & (if (is.null(excl)) TRUE else !grepl(excl, nn))); if (length(i)) names(d)[i[1]] else NA }
  c_ne <- achar("nota de empenho|^ne( |$)|ne ccor|^documento|empenho", "valor|data")
  c_pi <- achar("^pi( |$)|plano interno|pi codigo|codigo pi", "nome|descr")
  c_pd <- achar("pi nome|plano interno (nome|descr)|descricao do pi|pi descr")
  c_ug <- achar("ug (emitente|executora)|unidade gestora|^ug( |$)", "nome")
  if (is.na(c_ne) || is.na(c_pi)) { aviso("%s: não achei as colunas de nota de empenho e de PI (colunas: %s).", basename(f), paste(names(d), collapse = ", ")); next }
  x <- data.table(ne = d[[c_ne]], pi = toupper(trimws(d[[c_pi]])),
                  pi_desc = if (!is.na(c_pd)) d[[c_pd]] else NA_character_,
                  ug = if (!is.na(c_ug)) so_digitos(d[[c_ug]]) else NA_character_)
  x[, chave := chave_ne(ne, ug)]
  pis <- rbind(pis, x[!is.na(chave) & pi != ""], fill = TRUE)
  msg("Tesouro Gerencial: %s com %d NEs com PI", basename(f), nrow(x[!is.na(chave) & pi != ""]))
}
ne[, `:=`(pi = NA_character_, pi_desc = NA_character_)]
if (nrow(pis)) {
  pis <- unique(pis, by = c("chave", "pi"))
  com_ug <- pis[nchar(chave) > 12]
  if (nrow(com_ug)) ne[com_ug, on = "chave", `:=`(pi = i.pi, pi_desc = i.pi_desc)]
  sem_ug <- pis[nchar(chave) == 12]   # só o número resumido: casa se for único entre as NEs coletadas
  if (nrow(sem_ug)) {
    ne[, res := resumido(documento)]
    unicos <- ne[, .N, by = res][N == 1]$res
    sem_ug <- sem_ug[chave %in% unicos]
    ne[sem_ug, on = c(res = "chave"), `:=`(pi = fifelse(is.na(pi), i.pi, pi), pi_desc = fifelse(is.na(pi_desc), i.pi_desc, pi_desc))]
    ne[, res := NULL]
  }
  msg("PI encontrado para %d de %d notas de empenho", sum(!is.na(ne$pi)), nrow(ne))
} else if (length(arqs_tg)) aviso("Arquivos do Tesouro Gerencial presentes, mas nenhum PI foi lido.")

# ------------------------------------------------------------- classificação --
ne[, txt := norm_txt(paste(observacao, "|", acao_txt, "|", po_txt))]
casa <- function(r) {
  s <- rep(TRUE, nrow(ne))
  if (nzchar(r$favorecido)) s <- s & ne$favorecido == r$favorecido
  if (nzchar(r$ug))         s <- s & ne$ug %in% trimws(strsplit(r$ug, "[;|]")[[1]])
  if (nzchar(r$uo))         s <- s & ne$uo %in% trimws(strsplit(r$uo, "[;|]")[[1]])
  if (nzchar(r$acao))       s <- s & ne$acao %in% toupper(trimws(strsplit(r$acao, "[;|]")[[1]]))
  if (nzchar(r$po))         s <- s & ne$po %in% toupper(trimws(strsplit(r$po, "[;|]")[[1]]))
  if (nzchar(r$pi))         s <- s & !is.na(ne$pi) & ne$pi %in% toupper(trimws(strsplit(r$pi, "[;|]")[[1]]))
  if (nzchar(r$processo))   s <- s & grepl(r$processo, ifelse(is.na(ne$processo), "", ne$processo), perl = TRUE)
  if (nzchar(r$observacao)) s <- s & grepl(r$observacao, ne$txt, perl = TRUE, ignore.case = TRUE)
  s
}
vinc <- rbindlist(lapply(seq_len(nrow(regras)), function(i) {
  r <- regras[i]
  ok <- tryCatch(casa(r), error = function(e) { aviso("Regra %d de empenhos_regras.csv inválida: %s", i + 1, conditionMessage(e)); rep(FALSE, nrow(ne)) })
  if (any(ok)) data.table(chave = ne$chave[ok], frente = r$frente_id, origem = if (nzchar(r$descricao)) r$descricao else sprintf("regra %d", i))
}), fill = TRUE)
if (!nrow(vinc)) vinc <- data.table(chave = character(), frente = character(), origem = character())
if (nrow(manuais)) {
  manuais[, chave := chave_ne(documento)]
  exc <- manuais[tolower(operacao) == "excluir"]
  inc <- manuais[tolower(operacao) != "excluir"]
  if (nrow(exc)) vinc <- vinc[!exc[, .(chave, frente = frente_id)], on = .(chave, frente)]
  if (nrow(inc)) vinc <- rbind(vinc, inc[, .(chave, frente = frente_id, origem = paste0("manual", ifelse(observacao != "", paste0(": ", observacao), "")))])
}
vinc <- unique(vinc, by = c("chave", "frente"))

# ---------------------------------------------------------------- saída --
ne <- merge(ne, agg_imp, by = "chave", all.x = TRUE)
ne[is.na(liquidado), liquidado := 0]; ne[is.na(pago), pago := 0]
fr_por_ne <- vinc[, .(frentes = list(unique(frente)), origens = list(unique(origem))), by = chave]
ne <- merge(ne, fr_por_ne, by = "chave", all.x = TRUE)

# série mensal por frente (empenho pela data da NE; liquidação/pagamento pela data do documento)
serie_e <- merge(ne[, .(chave, mes = format(data, "%Y-%m"), valor)], vinc[, .(chave, frente)], by = "chave", allow.cartesian = TRUE)
serie_e <- serie_e[, .(empenhado = sum(valor)), by = .(frente, mes)]
serie_p <- merge(imp[!is.na(chave), .(chave, mes, liquidado, pago = pago + rp_pago)], vinc[, .(chave, frente)], by = "chave", allow.cartesian = TRUE)
serie_p <- serie_p[, .(liquidado = sum(liquidado), pago = sum(pago)), by = .(frente, mes)]
serie <- merge(serie_e, serie_p, by = c("frente", "mes"), all = TRUE)
for (c in c("empenhado", "liquidado", "pago")) serie[is.na(get(c)), (c) := 0]
setorder(serie, frente, mes)

lista_ne <- lapply(seq_len(nrow(ne)), function(i) {
  x <- ne[i]
  list(k = x$chave, doc = x$documento, res = x$resumido, data = as.character(x$data), especie = x$especie,
       ug = x$ug, ug_nome = x$ug_nome, uo = x$uo, uo_nome = x$uo_nome, orgao = x$orgao,
       acao = x$acao, acao_txt = x$acao_txt, po = x$po, po_txt = x$po_txt, elemento = x$elemento,
       processo = x$processo, fav = x$favorecido, fav_nome = x$favorecido_nome, obs = x$observacao,
       pi = x$pi, pi_desc = x$pi_desc, v = round(c(x$valor, x$liquidado, x$pago), 2),
       frentes = if (is.null(x$frentes[[1]])) I(character(0)) else I(x$frentes[[1]]),
       origens = if (is.null(x$origens[[1]])) I(character(0)) else I(x$origens[[1]]))
})
saida("ok", list(notas = lista_ne, serie = serie,
                 resumo_pi = list(arquivos = I(basename(arqs_tg)), nes_com_pi = sum(!is.na(ne$pi)), total_nes = nrow(ne))))
msg("OK: %d NEs, %d vinculadas a alguma frente, %d chamadas à API -> site/dados/empenhos.json",
    nrow(ne), sum(lengths(ne$frentes) > 0), chamadas)

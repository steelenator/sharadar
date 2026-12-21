#!/usr/bin/env Rscript
### Emacs mode spec: -*- mode: R; -*-
### Offline tests for the R daily update and extract (lib/*.R, bin/).  No
### database, no API, no mail: pure logic, plus the command lines.
### Run: Rscript tests/test-daily.R

options(warn = 2, width = 120)

fail <- function(...) {
    cat("FAIL: ", sprintf(...), "\n", sep = "")
    quit(save = "no", status = 1)
}

ok <- function(label) {
    cat("ok  ", label, "\n", sep = "")
}

expect <- function(label, actual, expected) {
    if (! identical(actual, expected)) {
        fail("%s\n  expected: %s\n  actual:   %s", label,
             paste(deparse(expected), collapse = " "), paste(deparse(actual),
                 collapse = " "))
    }
    ok(label)
}

args0 <- commandArgs(trailingOnly = FALSE)
file.arg <- grep("^--file=", args0, value = TRUE)
test.dir <- if (length(file.arg) == 1) {
    dirname(normalizePath(sub("^--file=", "", file.arg)))
} else {
    normalizePath("tests")
}
sharadar.root <- normalizePath(file.path(test.dir, ".."))
lib.dir <- file.path(sharadar.root, "lib")
bin.dir <- file.path(sharadar.root, "bin")

for (f in c(
    file.path(bin.dir, "update-sharadar-daily"),
    file.path(bin.dir, "update-sharadar-extract"),
    file.path(lib.dir, "params.R"),
    file.path(lib.dir, "sharadar.R"),
    file.path(lib.dir, "extract.R"),
    file.path(lib.dir, "daily.R")
)) {
    parsed <- try(parse(file = f), silent = TRUE)
    if (inherits(parsed, "try-error")) {
        fail("parse %s: %s", f, parsed)
    }
    ok(sprintf("parse %s", basename(f)))
}

library(docopt)
library(robr)
source(file.path(lib.dir, "params.R"))
source(file.path(lib.dir, "sharadar.R"))
source(file.path(lib.dir, "extract.R"))
source(file.path(lib.dir, "daily.R"))
invisible(Sys.setlocale("LC_TIME", "C"))
invisible(Sys.setlocale("LC_COLLATE", "C"))
tmp <- tempfile("shr-test-")

## --- state safety ------------------------------------------------------------
## A run that reaches run.daily() rewrites AVOID_STALE_STATE, which defaults to
## $HOME/log/avoid_stale_mailed.  In production that is the real escalation state, so
## the suite must never use it: every command run gets a state file under
## tempdir() (run.bin), the suite's own environment too, and the real default
## path is checked at the end to be exactly as it was at the start.
real.state <- file.path(Sys.getenv("HOME"), "log", "avoid_stale_mailed")

state.snap <- function(path)
{
    i <- file.info(path)
    return(list(exists = file.exists(path), size = i$size, mtime = as.numeric(i$mtime),
                md5 = if (file.exists(path)) unname(tools::md5sum(path))
                      else NA_character_))
}
real.state.before <- state.snap(real.state)
test.state <- tempfile("avoid-stale-state-")
Sys.setenv(AVOID_STALE_STATE = test.state)
dir.create(tmp)
cfg0 <- list(avoid.surge.max = 5, avoid.max.days = 7)

## --- SQL files ---------------------------------------------------------------
for (f in list.files(file.path(sharadar.root, "sql"), pattern = "\\.sql$",
    recursive = TRUE)) {
    lines <- readLines(file.path(sharadar.root, "sql", f))
    if (any(grepl("^[[:space:]]*--.*\\{\\{", lines))) {
        fail("placeholder in a comment in sql/%s", f)
    }
}
ok("no placeholder sits in an SQL comment")

s <- sql.split(paste0("-- c;\nSELECT 1;\nSET @a = 2;  \nDELIMITER //\nBEGIN NOT ATOMIC\n",
                      paste0("  IF @a > 0 THEN\n    SIGNAL SQLSTATE '45000';\n",
                             "  END IF;\nEND//\n"),
                      "DELIMITER ;\n  -- trailing comment\nSELECT 3"))
expect("sql.split honours comments, DELIMITER and a last statement without ;", s,
       c("SELECT 1", "SET @a = 2",
         paste0("BEGIN NOT ATOMIC\n  IF @a > 0 THEN\n    SIGNAL SQLSTATE '45000';\n",
                "  END IF;\nEND"),
         "SELECT 3"))
sl <- sql.split.lines(paste0("SELECT 1;\n\n-- c\nDELIMITER //\n\nBEGIN NOT ATOMIC\n",
                             paste0("  SELECT 2;\nEND//\nDELIMITER ;\n",
                                    "  SELECT *\n    FROM nope")))
expect("sql.split.lines: first line of each statement, as mysql counts", sl$line, c(1L,
    6L, 10L))
expect("sql.split.lines: echo keeps later lines' indentation", sl$echo[3],
       "SELECT *\n    FROM nope")

## The upsert script is laid out like the bash heredoc, so "at line N" agrees.
expect("sql/daily/upsert.sql starts with the SET SESSION of the bash heredoc",
       readLines(file.path(sharadar.root, "sql", "daily", "upsert.sql"), n = 1),
       "SET SESSION sql_mode = '{{SQL_MODE}}';")
expect("sql.returns.rows: SELECT", sql.returns.rows("SELECT CONCAT('a', 1)"), TRUE)
expect("sql.returns.rows: SELECT INTO @",
       sql.returns.rows("SELECT COUNT(*) INTO @n FROM x"), FALSE)
expect("sql.returns.rows: SELECT ... INTO @a, @b over lines",
       sql.returns.rows(paste0("SELECT COUNT(*), GROUP_CONCAT(t)\n",
                               "  INTO @unsnapped, @t\nFROM x")),
       FALSE)
expect("sql.returns.rows: INSERT ... SELECT",
    sql.returns.rows("INSERT INTO x SELECT 1"), FALSE)
expect("sql.returns.rows: SHOW", sql.returns.rows("SHOW WARNINGS LIMIT 20"), TRUE)
expect("sql.fill", sql.fill("a {{X}} b {{Y}}", list(X = "1", Y = "two\nlines")),
       "a 1 b two\nlines")
r <- try(sql.fill("a {{X}} {{Z}}", list(X = 1)), silent = TRUE)
expect("sql.fill stops on a leftover placeholder",
       inherits(r, "try-error") && grepl("{{Z}}", r, fixed = TRUE), TRUE)
for (n in c("extract/prepare", "extract/fail_if_bad", "extract/watermarks",
    "daily/avoid_active",
            "daily/prev_trading_day", "daily/split_avoid_tickers", "daily/new_splits")) {
    sql.split(sql.file(n))
}
ok("placeholder-free SQL files load and split")

df <- data.frame(a = c("x", NA), b = as.Date(c("2026-12-08", NA)), n = c(3, 1e6),
    d = c(0.25, NA),
                 stringsAsFactors = FALSE)
expect("rows.as.lines prints like mysql -N -B", rows.as.lines(df),
       c("x\t2026-12-08\t3\t0.25", "NULL\tNULL\t1000000\tNULL"))

## MariaDB 10.5 returns CONCAT('text ', COUNT(*)) as a binary string; RMariaDB gives a
## blob and
## the line printed as "<raw>" instead of
## "rebuilding 75 permatickers in full and 9 other rows".
bl <- blob::blob(charToRaw("rebuilding 75 permatickers in full and 9 other rows"), NULL,
                 charToRaw("caf\xc3\xa9"))
expect("rows.as.lines prints a binary string column as text, NULL as NULL",
       rows.as.lines(data.frame(a = bl)),
       c("rebuilding 75 permatickers in full and 9 other rows", "NULL", "caf\u00e9"))
expect("rows.as.lines: blob next to other columns",
       rows.as.lines(data.frame(n = 1:2, a = blob::blob(charToRaw("x"), charToRaw("y")))),
       c("1\tx", "2\ty"))

## --- extract SQL pieces ------------------------------------------------------
expect("ignore.list.sql", ignore.list.sql(" LICN:2026-11-20  ABC:2026-01-02 "),
       "'LICN:2026-11-20','ABC:2026-01-02'")
expect("ignore.list.sql empty", ignore.list.sql(""), "")
k <- k.sql("0.02")
expect("k.sql", k$K,
       paste0("IF(((s.closeunadj / NULLIF(s.close, 0)) IS NULL OR ",
              paste0("ABS((s.closeunadj / NULLIF(s.close, 0)) / COALESCE(sp.k, 1)",
                     " - 1) <= 0.02), "),
              "COALESCE(sp.k, 1), (s.closeunadj / NULLIF(s.close, 0)))"))
od <- on.dup.sql("extract_daily")
expect("on.dup.sql assigns lastupdated last",
       grepl("`extract_daily`.`lastupdated` = IF\\(.*\\)$", od) &&
           ! grepl("lastupdated` = IF.*`ticker` = IF", od), TRUE)
expect("on.dup.sql covers every column",
       lengths(regmatches(od, gregexpr("= IF\\(", od))), length(params$on.dup.cols) + 1L)
d <- full.ddl(paste(readLines(file.path(sharadar.root, "schemas", "derived",
                                        "extract_daily.sql")), collapse = "\n"))
expect("full.ddl: new table without secondary keys",
       grepl("^CREATE TABLE `extract_daily_new`", d$ddl) && ! grepl("\n *KEY ", d$ddl) &&
       grepl("PRIMARY KEY \\(`date`, `permaticker`\\)\n\\)", d$ddl), TRUE)
expect("full.ddl: addkeys", d$addkeys,
       paste0("ADD KEY `extract_daily_permaticker_date_idx` (`permaticker`, `date`),",
              "ADD KEY `extract_daily_ticker_date_idx` (`ticker`, `date`)"))
expect("full.ddl: stage table keyed by yr",
       grepl(paste0("`yr` SMALLINT NOT NULL,\n  PRIMARY KEY (`yr`, `ticker`, ",
                    "`date`, `permaticker`)"),
             d$stage, fixed = TRUE),
       TRUE)
bad <- extract.config()
bad$check.days <- "3x"
expect("extract.bad.knob", extract.bad.knob(bad), "--check-days (CHECK_DAYS)")
expect("extract.bad.knob ok", extract.bad.knob(extract.config()), NULL)

out <- c("rebuilding 71 permatickers in full and 337016 other rows",
         "check map overlaps: 0",
         "check splits without re-sent history: 2",
         paste0("  FCHL split 0.005 on 2026-12-03: 1 of 314 earlier rows unadjusted ",
                "(1 in the last 30 days) 2026-11-25..2026-11-25"),
         paste0("  RC split 0.1 on 2026-12-08: 3478 of 3478 earlier rows unadjusted ",
                "(20 in the last 30 days) 2013-02-08..2026-12-07"),
         paste0("check coverage on 2026-12-08: 6208 stocks rows, 6208 extract rows, ",
                "0 without a tickers row"),
         paste0("warning: 25 rows in the last 30 days with k matching no split ",
                "(kept raw): ",
                "FCHL LICN RC VWAV"),
         "avoid added: RC (unadjusted_split 2026-12-08)")
expect("extract.summary.lines (split notes and coverage)", extract.summary.lines(out,
    "ok"),
       c("status=ok", "rebuild=71 permatickers in full and 337016 other rows",
           "overlaps=0",
         "split_problems=2",
         "split=FCHL|0.005|2026-12-03|1|314|1|2026-11-25|2026-11-25",
         "split=RC|0.1|2026-12-08|3478|3478|20|2013-02-08|2026-12-07",
         "maxdate=2026-12-08", "coverage_stocks=6208", "coverage_extract=6208",
         "coverage_unmapped=0",
         "warning_unsnapped=25", "warning_tickers=FCHL LICN RC VWAV"))

## --- dates and trading days --------------------------------------------------
expect("quarter.end.on.or.before mid-quarter", quarter.end.on.or.before("2026-10-25"),
       "2026-09-30")
expect("quarter.end.on.or.before on a quarter end",
    quarter.end.on.or.before("2026-06-30"),
       "2026-06-30")
expect("quarter.end.on.or.before in Q1", quarter.end.on.or.before("2026-02-14"),
    "2025-12-31")
expect("quarter.end.on.or.before in March", quarter.end.on.or.before("2026-03-30"),
    "2025-12-31")
expect("quarter.end.on.or.before Dec 31", quarter.end.on.or.before("2026-12-31"),
    "2026-12-31")
expect("api.window.from", api.window.from("2026-12-09"), as.Date("2025-12-10"))
expect("api.window.from Feb 29 (as GNU date: 2027-03-01 + 1)",
       api.window.from("2028-02-29"), as.Date("2027-03-02"))
expect("fmt.day", fmt.day("2026-11-20"), "Fri 2026-11-20")
expect("fmt.day NULL/empty", c(fmt.day(""), fmt.day("NULL"), fmt.day("?")), c("?", "?",
    "?"))

v <- extract.verdict("2026-12-08", "2026-12-08", "2026-12-08", 0)
expect("verdict OK", v,
       list(verdict = "OK",
            note = paste0("extract_daily is current through Tue 2026-12-08 ",
                          "(previous trading day Tue 2026-12-08).")))
v <- extract.verdict("2026-12-07", "2026-12-08", "2026-12-07", 1)
expect("verdict OK behind stocks after a failed extract", v$note,
       paste0("extract_daily is current through Mon 2026-12-07 ",
              paste0("(previous trading day Mon 2026-12-07), but behind stocks ",
                     "(Tue 2026-12-08). "),
              "the incremental extract failed and was rolled back, ",
              "so extract_daily is unchanged since its last build."))
expect("verdict ATTENTION when behind the previous trading day",
       extract.verdict("2026-12-04", "2026-12-08", "2026-12-08", 0),
       list(verdict = "ATTENTION",
            note = paste0("extract_daily is through Fri 2026-12-04; ",
                          paste("downstream jobs need the previous trading day",
                                "Tue 2026-12-08."))))
expect("verdict ATTENTION with no calendar",
       extract.verdict("2026-12-08", "", "", 0)$verdict, "ATTENTION")
expect("verdict ATTENTION with no extract",
       extract.verdict("", "2026-12-08", "2026-12-08", 0)$note,
       "extract_daily is empty or unreadable.")

## --- CSV handling ---------------------------------------------------------------
expect("csv.field like cut", csv.field(c("a,b,c", "a,,c", "a,b", "nocomma", "a,b,"), 3),
       c("c", "c", "", "nocomma", ""))
acts <- c("2026-12-08,split,SPLA,\"SPLA, Inc.\",2.0,,",
    "2026-12-07,adrratiosplit,ZZZ,Z,0.5,,",
          "2026-12-03,dividend,T01,T,0.31,,", "2026-12-07,split,AAA,A,0.1,,",
          "2026-12-08,split,SPLA,x,2,,")
expect("tickers.with.splits (sort -u, C order)", tickers.with.splits(acts),
       c("AAA", "SPLA", "ZZZ"))
expect("ticker.labels", ticker.labels(c("stocks,1,A", "funds,2,B", "stocks,3,C",
    "SEP,4,D")),
       "SEP=1 funds=1 stocks=2 ")
expect("unknown.ticker.labels",
       unknown.ticker.labels(c("stocks,1,A", "SF9,2,B", "weird,3,C")), c("SF9", "weird"))
expect("ticker.chunks", ticker.chunks(c("A", "B", "C", "D", "E"), 2), c("A,B", "C,D",
    "E"))
expect("ticker.chunks empty", ticker.chunks(character(), 30), character())
expect("radix.sort.unique uses C order",
       radix.sort.unique(c("b", "B", "a", "BRK.B", "BRKB", "b")),
       c("B", "BRK.B", "BRKB", "a", "b"))
pg <- file.path(tmp, "page")
writeBin(charToRaw("h1,h2\nx,1\ny,2"), pg)
expect("page.lines without a final newline", page.lines(pg), c("h1,h2", "x,1", "y,2"))
writeBin(charToRaw("h1,h2\r\nx,1\r\n"), pg)
expect("page.lines keeps \\r", page.lines(pg), c("h1,h2\r", "x,1\r"))
invisible(file.create(pg))
expect("page.lines empty page", page.lines(pg), character())

kf <- file.path(tmp, "key")
writeLines(c("# Sharadar key", "   ", "  # another comment", " AB CD12 ", "second"), kf)
expect("read.api.key: first non-comment line, whitespace removed", read.api.key(kf),
    "ABCD12")
writeLines(c("# nothing"), kf)
expect("read.api.key: no key", read.api.key(kf), "")

## --- avoid assessment -----------------------------------------------------------
mk <- function(...) {
    m <- rbind(...)
    as.data.frame(m, stringsAsFactors = FALSE)
}
active <- mk(c("SPRC", "unadjusted_split", "2026-11-27", "2026-11-28", "11", "auto",
               "split 0.2 on 2026-11-27: ..."),
             c("FCHL", "unadjusted_split", "2026-12-03", "2026-12-04", "5", "auto", "-"),
             c("RC", "unadjusted_split", "2026-12-08", "2026-12-09", "0", "auto",
                 "split 0.1"),
             c("MAN", "manual", "-", "2026-12-09", "0", "manual", "-"),
             c("SPRC", "other", "-", "2026-11-28", "11", "manual", "-"))
cleared <- mk(c("VABK", "unadjusted_split", "2026-11-20", "2026-11-21", "2026-12-09"))
recur <- mk(c("RC", "unadjusted_split", "2026-12-08", "2026-12-09", "2026-12-01"))
vanish <- mk(c("GONE", "-", "manual", "2026-12-01"),
             c("OLD", "1234", "unadjusted_split", "2026-11-01"))
a <- avoid.from.rows(active, cleared, recur, vanish, 7)
expect("avoid counts",
       c(a$active.count, a$new.count, a$new.auto.count, a$stale.count, a$cleared.count,
         a$recur.count, a$vanish.count),
       c(5, 2, 1, 2, 1, 1, 2))
expect("avoid tickers (first-seen order, unique)",
       c(a$active.tickers, a$stale.tickers, a$new.auto.tickers),
       c("SPRC, FCHL, RC, MAN", "SPRC", "RC"))
expect("avoid active lines", a$active.lines[c(1, 3, 4)],
       c(paste("  - SPRC (auto, unadjusted_split, since 2026-11-28, 11d):",
               "split 0.2 on 2026-11-27: ..."),
         "  - RC (auto, unadjusted_split, since 2026-12-09, 0d [new]): split 0.1",
         "  - MAN (manual, manual, since 2026-12-09, 0d [new])"))
expect("avoid cleared line", a$cleared.lines,
       "  - VABK cleared (unadjusted_split 2026-11-20, avoided 2026-11-21..2026-12-09)")
expect("avoid recur line", a$recur.lines,
       paste0("  - RC (unadjusted_split 2026-12-08) cleared on 2026-12-01, ",
              "quarantined again today"))
expect("avoid vanish lines", a$vanish.lines,
       c("  - GONE (manual) avoided since 2026-12-01, no stocks row on the latest date",
         paste0("  - OLD (unadjusted_split, permaticker 1234) avoided since 2026-11-01, ",
                "no stocks row on the latest date")))
expect("avoid summary line", avoid.summary.line(a, 7),
       paste0("  avoid: 5 active (SPRC, FCHL, RC, MAN; 2 new), 1 cleared today; ",
              "2 open >= 7d..."))   # shortened to 80 characters for the log
none <- avoid.from.rows(data.frame(), data.frame(), data.frame(), data.frame(), 7)
expect("avoid summary line: nothing to say", avoid.summary.line(none, 7), "")

## --- stale-escalation state -------------------------------------------------------
expect("stale.ticker.set", stale.ticker.set("SPRC, FCHL,  ,AAA"), c("AAA", "FCHL",
    "SPRC"))
expect("stale.ticker.set empty", stale.ticker.set(""), character())
expect("newly.stale", newly.stale(c("AAA", "FCHL", "SPRC"), c("SPRC")), "AAA, FCHL")
expect("newly.stale none", newly.stale(c("SPRC"), c("SPRC", "OLD")), "")
expect("next.stale.state after a mail", next.stale.state(c("A", "B"), c("B", "C"), TRUE),
       c("A", "B"))
expect("next.stale.state without a mail drops cleared, adds nothing",
       next.stale.state(c("A", "B"), c("B", "C"), FALSE), "B")

sf <- file.path(tmp, "log", "avoid_stale_mailed")
cfgs <- list(avoid.stale.state = sf)
st <- new.env(); st$avoid <- list(stale.tickers = "SPRC, FCHL")
save.avoid.stale.state(st, cfgs, mailed.ok = FALSE)
expect("no mail, no state: file not created", file.exists(sf), FALSE)
save.avoid.stale.state(st, cfgs, mailed.ok = TRUE)
expect("mail: state written (dir created, sorted)", readLines(sf), c("FCHL", "SPRC"))
expect("mailed.stale.set", mailed.stale.set(sf), c("FCHL", "SPRC"))
find.newly.stale.avoids(st, cfgs)
expect("nothing newly stale once mailed", st$avoid.stale.new, "")
st$avoid <- list(stale.tickers = "SPRC, NEW1")
find.newly.stale.avoids(st, cfgs)
expect("a new stale ticker is newly stale", st$avoid.stale.new, "NEW1")
save.avoid.stale.state(st, cfgs, mailed.ok = FALSE)
expect("failed mail keeps only still-stale mailed tickers", readLines(sf), "SPRC")
st$avoid <- list(stale.tickers = "")
save.avoid.stale.state(st, cfgs)
expect("empty stale set empties the file", c(file.exists(sf), length(readLines(sf))),
    c(1L, 0L))
expect("no temp files left behind",
       list.files(dirname(sf), all.files = TRUE, no.. = TRUE), "avoid_stale_mailed")
ro <- file.path(tmp, "ro")
dir.create(ro)
Sys.chmod(ro, "0555")
if (file.access(ro, 2) != 0) {
    st$avoid <- list(stale.tickers = "X")
    msg <- capture.output(save.avoid.stale.state(st,
                                                 list(avoid.stale.state = file.path(ro,
                                                     "s")),
                                                 mailed.ok = TRUE))
    expect("unwritable state warns, does not stop",
           any(grepl("^[0-9-]+ [0-9:]+ WARN  cannot write avoid stale state", msg)), TRUE)
} else {
    ok("unwritable state warns (skipped: running as root)")
}

## --- alerts and subjects ------------------------------------------------------------
quiet <- none
expect("is.avoid.alert: quiet day", is.avoid.alert("OK", quiet, "", 5), FALSE)
expect("is.avoid.alert: stale extract", is.avoid.alert("ATTENTION", quiet, "", 5), TRUE)
expect("is.avoid.alert: newly stale", is.avoid.alert("OK", quiet, "SPRC", 5), TRUE)
expect("is.avoid.alert: already-escalated stale avoid stays quiet",
       is.avoid.alert("OK", modifyList(quiet, list(stale.count = 1,
           stale.tickers = "SPRC")), "",
                      5),
       FALSE)
expect("is.avoid.alert: recurrence",
       is.avoid.alert("OK", modifyList(quiet, list(recur.count = 1)), "", 5), TRUE)
expect("is.avoid.alert: vanished",
       is.avoid.alert("OK", modifyList(quiet, list(vanish.count = 1)), "", 5), TRUE)
expect("is.avoid.alert: surge",
       is.avoid.alert("OK", modifyList(quiet, list(new.auto.count = 5)), "", 5), TRUE)
expect("is.avoid.alert: below surge",
       is.avoid.alert("OK", modifyList(quiet, list(new.auto.count = 4)), "", 5), FALSE)

expect("subject: failed", mail.subject("failed", "ATTENTION", "2026-12-04", quiet, "",
    cfg0),
       "Sharadar daily failed \u2014 downstream attention")
expect("subject: stale extract", mail.subject("ok", "ATTENTION", "", quiet, "", cfg0),
       "Sharadar extract stale \u2014 extract through ? \u2014 downstream attention")
expect("subject: unexpected beats escalation",
       mail.subject("ok", "OK", "2026-12-08",
                    modifyList(quiet, list(recur.count = 1, recur.tickers = "RC",
                                           vanish.count = 2,
                                           vanish.tickers = "GONE, OLD",
                                           new.auto.count = 6)),
                    "SPRC", cfg0),
       paste0("Sharadar avoid unexpected (recurrence RC; vanished GONE, OLD; ",
              "6 new quarantines) \u2014 extract through 2026-12-08 \u2014 ",
              "downstream ok"))
expect("subject: escalation names only the newly stale",
       mail.subject("ok", "OK", "2026-12-08", quiet, "FCHL", cfg0),
       paste0("Sharadar avoid escalation (FCHL >= 7d) \u2014 extract through 2026-12-08 ",
              "\u2014 downstream ok"))
expect("subject: OK (MAIL_ON_SUCCESS)", mail.subject("ok", "OK", "2026-12-08", quiet,
    "", cfg0),
       "Sharadar daily ok \u2014 extract through 2026-12-08 \u2014 downstream ok")

## --- mail body sections -------------------------------------------------------------
st <- new.env()
st$errors <- c("stocks: MAX(date) is 6 days old (limit 4)")
st$verdict <- "OK"
st$extract.summary <- c("status=failed", "split_problems=21",
                        "split=RC|0.1|2026-12-08|3478|3478|20|2013-02-08|2026-12-07")
b <- mail.body.middle(st, cfg0, "failed", modifyList(a, list(new.auto.count = 0)))
expect("mail body: failure section", b[1:6],
       c("failure: 1 error(s)", "  - stocks: MAX(date) is 6 days old (limit 4)", "",
         paste0("  - RC split 0.1 on 2026-12-08: 3478 of 3478 earlier rows unadjusted ",
                "(20 in the last 30 days) 2013-02-08..2026-12-07"),
         "", "what to do"))
expect("mail body: has UNEXPECTED, ESCALATION and QUARANTINED",
       all(c("unexpected",
           "escalation: 2 active sharadar.avoid entry/entries open >= 7 days",
             "quarantined (context; active names can be excluded downstream)") %in% b),
                 TRUE)
expect("new.splits.lines",
       new.splits.lines(c("RC 2026-12-08 0.1", "ZZ 2026-12-10 2"), "2026-12-07",
           "2026-12-08"),
       c("  new splits dated after extract_daily (Mon 2026-12-07):",
           "    RC  2026-12-08  0.1",
         "    ZZ  2026-12-10  2",
         paste("    (no prices on those dates yet;",
               "they will matter once stocks moves forward)")))
expect("new.splits.lines none", new.splits.lines(character(), "2026-12-07", "2026-12-08"),
       character())
expect("daily.start.stamp",
       daily.start.stamp(as.POSIXct("2026-12-09 06:15:01", tz = "America/New_York")),
       "Wed 9 Dec 2026, 06:15 EST")

## --- settings and command lines ---------------------------------------------------
Sys.setenv(LOOKBACK = "3", MAIL_ON_SUCCESS = "", RUN_EXTRACT = "", TABLES = "",
    MYSQL_DB = "")
expect("option.value: option first",
       option.value(list("--db" = "x"), "--db", "MYSQL_DB", "sharadar"), "x")
expect("option.value: environment next", option.value(list(), "--lookback", "LOOKBACK",
    "7"), "3")
expect("option.value: empty variable counts as unset",
       option.value(list("--db" = NULL), "--db", "MYSQL_DB", "sharadar"),
       "sharadar")
r <- try(whole.number("3x", "--lookback (LOOKBACK)"), silent = TRUE)
expect("whole.number stops on a bad value",
       inherits(r, "try-error") &&
           grepl("--lookback (LOOKBACK) must be a whole number (got '3x')", r,
               fixed = TRUE),
       TRUE)
cfg <- daily.config()
expect("daily.config from the environment",
       list(cfg$db, cfg$lookback, cfg$is.mail.on.success, cfg$is.extract,
           cfg$repull.chunk),
       list("sharadar", 3, FALSE, TRUE, 30))
Sys.setenv(MAIL_ON_SUCCESS = "1", RUN_EXTRACT = "0", REPULL_CHUNK = "99")
cfg <- daily.config(list("--lookback" = "5"))
expect("daily.config: options beat the environment, switches and the 30-ticker cap",
       list(cfg$lookback, cfg$is.mail.on.success, cfg$is.extract, cfg$repull.chunk),
       list(5, TRUE, FALSE, 30))
Sys.unsetenv(c("LOOKBACK", "MAIL_ON_SUCCESS", "RUN_EXTRACT", "REPULL_CHUNK", "TABLES",
    "MYSQL_DB"))
expect("selected.tables: blank is the default set", selected.tables(" "),
    params$default.tables)
expect("selected.tables: commas or spaces", selected.tables("stocks,daily tickers"),
       c("stocks", "daily", "tickers"))
msg <- capture.output(r <- selected.tables("stocks,nope"))
expect("selected.tables: unknown table logged as an error",
       list(r, grepl(" ERROR unknown table 'nope' in TABLES", msg)),
       list(NULL, TRUE))
expect("ignore.list.sql takes commas", ignore.list.sql("A:2026-01-02,B:2026-01-03"),
       "'A:2026-01-02','B:2026-01-03'")
cfg <- extract.config(list("--k-tol" = "0.05", "--db" = "y"), mode = "check")
expect("extract.config: options", list(cfg$k.tol, cfg$db, cfg$mode, cfg$check.days),
       list("0.05", "y", "check", "30"))

msg <- capture.output(logr_info("hello %s", "world"))
expect("logr line: local time, level, message",
       grepl(paste0("^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}",
                    " INFO  hello world$"), msg),
       TRUE)
sink.out <- capture.output({
    con <- run.log.start()
    logr_info("one")
    writeLines(c("raw a", "raw b"))
    log <- run.log.lines(con)
    run.log.stop(con)
})
expect("run log copies logr and raw lines and still prints them",
       list(sub("^[0-9-]+ [0-9:]+ ", "", log), length(sink.out)),
       list(c("INFO  one", "raw a", "raw b"), 3L))

run.bin <- function(name, args, env = character()) {
    ## Never the default path: a state file under tempdir() unless the caller
    ## names another one, and that one must be under tempdir() too.
    given <- sub("^AVOID_STALE_STATE=", "", grep("^AVOID_STALE_STATE=", env,
        value = TRUE))
    if (length(given) == 0) {
        env <- c(env, paste0("AVOID_STALE_STATE=", test.state))
    } else if (! all(startsWith(normalizePath(given, mustWork = FALSE),
                                normalizePath(tempdir())))) {
        stop(sprintf("run.bin: AVOID_STALE_STATE must be under tempdir(): %s", given),
             call. = FALSE)
    }
    out <- suppressWarnings(system2(file.path(bin.dir, name), args, stdout = TRUE,
                                    stderr = TRUE, env = env))
    list(status = attr(out, "status") %||% 0L, out = out)
}
r <- run.bin("update-sharadar-daily", "--help")
expect("daily --help: usage, exit 0",
       list(r$status, any(r$out == "  update-sharadar-daily [options]")), list(0L, TRUE))
expect("daily --help: defaults from the environment",
       any(grepl("(MYSQL_DB) [default: sharadar_x]",
                 run.bin("update-sharadar-daily", "-h", "MYSQL_DB=sharadar_x")$out,
                 fixed = TRUE)), TRUE)
expect("daily: bad option exits 1", run.bin("update-sharadar-daily", "--nope")$status, 1L)
r <- run.bin("update-sharadar-daily", "--lookback=x")
expect("daily: bad number logged, exit 1",
       list(r$status,
            any(grepl(" ERROR --lookback (LOOKBACK) must be a whole number (got 'x')",
                r$out,
                      fixed = TRUE))),
       list(1L, TRUE))
expect("extract --help: exit 0", run.bin("update-sharadar-extract", "-h")$status, 0L)
expect("extract: bad mode exits 2", run.bin("update-sharadar-extract",
    "sideways")$status, 2L)
expect("extract: two modes exit 2",
       run.bin("update-sharadar-extract", c("full", "check"))$status, 2L)
expect("extract: bad option exits 2", run.bin("update-sharadar-extract",
    "--nope")$status, 2L)
r <- run.bin("update-sharadar-extract", c("--k-tol=x", "check"))
expect("extract: bad number exits 2",
       list(r$status, any(grepl(" ERROR --k-tol (K_TOL) must be a number", r$out,
           fixed = TRUE))),
       list(2L, TRUE))

## --- success line ---------------------------------------------------------------
## Rob's rule: the log ends with a "success" line and a blank line, unless the
## run failed.  These paths need no database: bad usage and a missing key.
success.re <- "^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} INFO  success$"

ends.with.success <- function(out)
{
    n <- length(out)
    return(n >= 2 && grepl(success.re, out[n - 1]) && out[n] == "")
}
last.two <- function(name, args, env = character())
{
    r <- run.bin(name, args, env)
    return(list(status = r$status, success = ends.with.success(r$out)))
}
expect("daily: bad option exits 1 without a success line",
       last.two("update-sharadar-daily", "--nope"), list(status = 1L, success = FALSE))
expect("daily: missing key file exits 1 without a success line",
       last.two("update-sharadar-daily", character(),
                c("KEY_FILE=/nonexistent/key", "MYSQL_DB=shr_test_none",
                  "MAIL_CMD=/usr/bin/true")),
       list(status = 1L, success = FALSE))
expect("extract: bad option exits 2 without a success line",
       last.two("update-sharadar-extract", "--nope"), list(status = 2L, success = FALSE))
expect("extract: bad mode exits 2 without a success line",
       last.two("update-sharadar-extract", "sideways"), list(status = 2L,
           success = FALSE))
expect("extract: bad number exits 2 without a success line",
       last.two("update-sharadar-extract", c("--k-tol=x", "check")),
       list(status = 2L, success = FALSE))
expect("--help prints no success line",
       list(last.two("update-sharadar-daily", "--help")$success,
            last.two("update-sharadar-extract", "--help")$success),
       list(FALSE, FALSE))
out <- capture.output(logr_info("success\n"))
expect("ends.with.success: logr_info(\"success\\n\") is a success line and a blank line",
       list(ends.with.success(out), length(out)), list(TRUE, 2L))
expect("ends.with.success: the bash-style 'Success.' line does not count",
       ends.with.success(c(sub("success$", "Success.", out[1]), "")), FALSE)
## The entry points log it only when the run returned 0, after run.daily() or
## run.extract() (the daily calls run.extract(), so it is not logged inside).
for (nm in c("update-sharadar-daily", "update-sharadar-extract")) {
    src <- readLines(file.path(bin.dir, nm), warn = FALSE)
    i <- grep('^    logr_info\\("success\\\\n"\\)$', src)
    expect(sprintf("%s: one success line, guarded by status == 0L", nm),
           list(length(i), src[i - 1]), list(1L, "if (status == 0L) {"))
}

release.version <- release_version(file.path(sharadar.root, "etc", "version.txt"))

## --- opening lines and lower-case messages --------------------------------------
## Rob's rule: the log starts with the command line and the release, and log
## messages are lower-case.  Messages are the text after logr's
## "DATE TIME LEVEL " prefix.
msg.of <- function(line)
{
    return(sub(paste0("^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} ",
                      "(DEBUG|INFO|WARN|ERROR) +"),
               "", line))
}
logr.re <- paste0("^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} ",
                  "(DEBUG|INFO|WARN|ERROR) ")
opening <- function(name, args, env = character())
{
    r <- run.bin(name, args, env)
    lines <- msg.of(r$out[grepl(logr.re, r$out)])
    return(lines[1:2])
}
expect("daily: log starts with the command line and the release",
       opening("update-sharadar-daily", character(),
               c("KEY_FILE=/nonexistent/key", "MYSQL_DB=shr_test_none",
                 "MAIL_CMD=/usr/bin/true")),
       c("update-sharadar-daily ", sprintf("release %s", release.version)))
expect("daily: the command-line line lists the arguments",
       opening("update-sharadar-daily", "--lookback=x")[1],
       "update-sharadar-daily --lookback=x")
expect("extract: log starts with the command line and the release",
       opening("update-sharadar-extract", c("--k-tol=x", "check")),
       c("update-sharadar-extract --k-tol=x check", sprintf("release %s",
           release.version)))
expect("release.version is the first token of etc/version.txt",
       release.version,
       scan(file.path(sharadar.root, "etc", "version.txt"), what = character(0), n = 1,
            quiet = TRUE, comment.char = "#"))

## Lower-case: a capital is allowed only in a kept token (proper noun
## Sharadar, SQL functions and identifiers such as MAX(date), environment
## variables, acronyms) or in a data value (tickers are upper-case).
kept <- paste(c("Sharadar", "MAX\\(date\\)", "MIN\\(date\\)", "MAX\\(lastupdated\\)",
                "ANALYZE TABLE", "CSV", "TABLES", "SQL", "SHARADAR_TABLE_CODE_SQL",
                    "R error"),
              collapse = "|")
lower.prose <- function(msg)
{
    msg <- gsub(kept, "", msg)
    ## Drop upper-case data tokens: tickers and labels (e.g. SEP, SF1).
    words <- strsplit(msg, "[[:space:],()]+")[[1]]
    words <- words[! grepl("^[A-Z0-9.\\-]+$", words)]
    return(! any(grepl("[A-Z]", words)))
}
r <- run.bin("update-sharadar-daily", character(),
             c("KEY_FILE=/nonexistent/key", "MYSQL_DB=shr_test_none",
                 "MAIL_CMD=/usr/bin/true"))
msgs <- msg.of(r$out[grepl(logr.re, r$out)])
expect("daily (missing key): every log message is lower-case prose",
       all(vapply(msgs, lower.prose, logical(1))), TRUE)
expect("daily (missing key): 'failed in'",
       c(TRUE, any(grepl("^failed in [0-9]+s$", msgs)),
         any(grepl("Success", msgs))),
       c(TRUE, TRUE, FALSE))
expect("lower.prose catches a capitalised message",
       c(lower.prose("Starting daily update"),
           lower.prose("stocks: MAX(date) is 6 days old")),
       c(FALSE, TRUE))

## The mail subject and body prose.
quiet2 <- list(active.count = 0, cleared.count = 0, recur.count = 0, vanish.count = 0,
               new.auto.count = 0, stale.count = 0)
subj <- c(mail.subject("failed", "ATTENTION", "2026-12-04", quiet2, "", cfg0),
          mail.subject("ok", "OK", "2026-12-08", quiet2, "", cfg0))
expect("mail subject: prose lower-case, 'Sharadar' kept",
       c(subj, all(vapply(sub("^Sharadar", "", subj), lower.prose, logical(1)))),
       c("Sharadar daily failed \u2014 downstream attention",
         "Sharadar daily ok \u2014 extract through 2026-12-08 \u2014 downstream ok",
             TRUE))

## --- the real default state path is untouched ----------------------------------
## A failing daily run rewrites the state file it is given (here a stale ticker
## goes from "mailed" to "no longer stale").  It must be the temp file.
writeLines("SPRC", test.state)
r <- run.bin("update-sharadar-daily", character(),
             c("KEY_FILE=/nonexistent/key", "MYSQL_DB=shr_test_none",
                 "MAIL_CMD=/usr/bin/true"))
expect("daily (missing key): rewrites the temp state file, not the default",
       list(r$status, length(readLines(test.state))), list(1L, 0L))
expect("run.bin rejects a state path outside tempdir()",
       tryCatch(run.bin("update-sharadar-daily", "--help", "AVOID_STALE_STATE=/x/y"),
                error = function(e) "stopped"),
       "stopped")
expect("the real default AVOID_STALE_STATE path is untouched by the suite",
       state.snap(real.state), real.state.before)

unlink(c(tmp, test.state), recursive = TRUE)
cat("all tests passed\n")

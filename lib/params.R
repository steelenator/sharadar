### Emacs mode spec: -*- mode: R; -*-
### Parameters collected here to avoid hard coding magic numbers and fixed
### strings in the main program.  Run-time settings (database, mail, look
### back windows...) are command line options; see bin/.

params <- local({
    ## Actions that end a security's listing (for delistaction).
    delist.actions <- paste0("'delisted','regulatorydelisting','voluntarydelisting',",
                             "'bankruptcyliquidation','acquisitionby','mergerfrom'")

    list(
        ## Strict mode: see bin/sharadar_lib.sh.
        sql.mode = paste0("STRICT_ALL_TABLES,NO_ZERO_DATE,NO_ZERO_IN_DATE,",
                          "ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION"),

        ## Bulk files label tickers rows with the old table codes; the v1.0
        ## API uses table names (see bin/sharadar_lib.sh, which must stay in
        ## step).
        table.code.sql = "CASE @table
    WHEN 'SEP'  THEN 'stocks'
    WHEN 'SF1'  THEN 'fundamentals'
    WHEN 'SF2'  THEN 'insiders'
    WHEN 'SF3B' THEN 'holdings'
    WHEN 'SFP'  THEN 'funds'
    ELSE @table END",
        table.names = c("stocks", "fundamentals", "insiders", "holdings", "funds"),

        ## Tables the daily update knows, and the ones it updates when
        ## --tables is not given.
        all.tables = c(
            "descriptions", "tickers", "fundamentals", "daily", "actions", "events",
            "sp500",
            "stocks", "funds", "metrics", "insiders", "holdings", "holdings_ticker",
            "holdings_investor"),
        default.tables = c("tickers", "actions", "daily", "stocks", "descriptions",
                           "fundamentals"),

        ## Tables pulled by lastupdated, and tables pulled by date.
        tables.with.lastupdated    = c("tickers", "fundamentals", "daily", "stocks",
                                       "funds",
                                       "metrics"),
        tables.without.lastupdated = c(
            "actions", "events", "sp500", "insiders", "holdings", "holdings_ticker",
            "holdings_investor"),

        ## Sharadar (Nasdaq Data Link) API.
        base.url = "https://api.sharadar.com/v1.0/data",

        ## Date range that means "all history" in an API query.
        from.all = "1900-01-01",
        to.all   = "2099-12-31",

        ## The API rejects requests for more tickers than this.
        max.repull.chunk = 30,

        delist.actions = delist.actions,

        ## Actions after which a permaticker's whole history is rebuilt.
        rebuild.actions = paste0("'split','adrratiosplit','tickerchangefrom',",
                                 "'tickerchangeto',",
                                 delist.actions),

        ## Columns of extract_daily, in INSERT order.
        extract.cols = paste0('`date`, `permaticker`, `ticker`, `curticker`, `open`, ',
                              '`high`, ',
                              '`low`, `close`, `volume`, `closeadj`,
  `openunadj`, `closeunadj`, `k`, `ksnapped`, `splitratio`, `divadj`, `div`,
  `dollarvolume`,
  `marketcap`, `ev`, `evebit`, `evebitda`, `pb`, `pe`, `ps`,
  `exchange`, `category`, `currency`, `sector`, `industry`, `scalemarketcap`,
  `isdelisted`,
  `islastday`, `delistaction`, `lastupdated`'),
        ## Columns an extract_daily collision may overwrite (lastupdated is
        ## handled on its own; see on.dup.sql).
        on.dup.cols = c(
            "ticker", "curticker", "open", "high", "low", "close", "volume", "closeadj",
            "openunadj",
            "closeunadj", "k", "ksnapped", "splitratio", "divadj", "div", "dollarvolume",
            "marketcap",
            "ev", "evebit", "evebitda", "pb", "pe", "ps", "exchange", "category",
            "currency",
            "sector",
            "industry", "scalemarketcap", "isdelisted", "islastday", "delistaction"),

        ## A split problem line in the extract check output.
        split.line.re = paste0("^[[:space:]]*([^[:space:]]+)[[:space:]]+split",
                               "[[:space:]]+",
                               "([^[:space:]]+)[[:space:]]+on[[:space:]]+([0-9-]+): ",
                               "([0-9]+) of ",
                               "([0-9]+) earlier rows unadjusted \\(([0-9]+) in the ",
                               "last ",
                               "[0-9]+ days\\) ([0-9-]+)\\.\\.([0-9-]+)")
    )
})

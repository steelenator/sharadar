-- Sharadar table schema: holdings_investor (MySQL)
-- As of 2026-08-18
-- https://api.sharadar.com/v1.0/schema/holdings_investor?format=mysql

CREATE TABLE IF NOT EXISTS `holdings_investor` (
  `date` VARCHAR(255),
  `investorid` VARCHAR(255),
  `investorname` VARCHAR(255),
  `shrholdings` BIGINT,
  `cllholdings` BIGINT,
  `putholdings` BIGINT,
  `wntholdings` BIGINT,
  `dbtholdings` BIGINT,
  `prfholdings` BIGINT,
  `fndholdings` BIGINT,
  `undholdings` BIGINT,
  `shrunits` DOUBLE,
  `cllunits` DOUBLE,
  `putunits` DOUBLE,
  `wntunits` DOUBLE,
  `dbtunits` DOUBLE,
  `prfunits` DOUBLE,
  `fndunits` DOUBLE,
  `undunits` DOUBLE,
  `shrvalue` DOUBLE,
  `cllvalue` DOUBLE,
  `putvalue` DOUBLE,
  `wntvalue` DOUBLE,
  `dbtvalue` DOUBLE,
  `prfvalue` DOUBLE,
  `fndvalue` DOUBLE,
  `undvalue` DOUBLE,
  `totalvalue` DOUBLE,
  `percentoftotal` DOUBLE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE UNIQUE INDEX `holdings_investor_date_investorid_idx` ON `holdings_investor` (`date`, `investorid`);

CREATE INDEX `holdings_investor_investorid_idx` ON `holdings_investor` (`investorid`);

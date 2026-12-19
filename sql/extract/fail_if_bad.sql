-- sql/extract/fail_if_bad.sql
DELIMITER //
BEGIN NOT ATOMIC
  IF @bad > 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'extract checks failed (see above)';
  END IF;
END//
DELIMITER ;

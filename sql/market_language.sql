-- Executed once inside BEGIN IMMEDIATE. Existing profiles have no explicit language.
ALTER TABLE survey_profile ADD COLUMN market_language TEXT CHECK(
  market_language IS NULL OR market_language GLOB '[a-z][a-z]' OR
  market_language GLOB '[a-z][a-z]-[a-z][a-z]');
DROP TRIGGER profile_identity;
CREATE TRIGGER profile_identity BEFORE UPDATE ON survey_profile BEGIN
  SELECT RAISE(ABORT,'Survey profile ID already identifies a different market, language, or currency');
END;
PRAGMA user_version = 3;

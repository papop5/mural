CREATE TABLE gemini_preview_quota (
  day date NOT NULL,
  scope text NOT NULL,
  requests integer NOT NULL CHECK (requests > 0),
  PRIMARY KEY (day, scope)
);

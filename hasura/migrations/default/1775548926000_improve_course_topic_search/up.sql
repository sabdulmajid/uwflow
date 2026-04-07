-- Improve course search for topic-oriented queries while preserving the
-- existing tsquery input used by the frontend.

-- DROP RELATED VIEWS AND FUNCTIONS
DROP TRIGGER refresh_section_meeting ON section_meeting;
DROP TRIGGER IF EXISTS refresh_course_section ON course_section;

DROP FUNCTION refresh_section_meeting_views;
DROP FUNCTION search_courses;
DROP FUNCTION search_profs;
DROP FUNCTION IF EXISTS course_search_tsquery;

DROP VIEW course_search_index;
DROP MATERIALIZED VIEW materialized.course_search_index;

-- RECREATE COURSE SEARCH INDEX WITH COURSE DESCRIPTIONS AND REQUISITES
CREATE MATERIALIZED VIEW materialized.course_search_index AS
SELECT
  course.id                                   AS course_id,
  course.code                                 AS code,
  course.name                                 AS name,
  ARRAY_TO_STRING(REGEXP_MATCHES(
    course.code, '^(.+?)[0-9]'), '')          AS course_letters,
  materialized.course_rating.filled_count     AS ratings,
  materialized.course_rating.liked            AS liked,
  materialized.course_rating.easy             AS easy,
  materialized.course_rating.useful           AS useful,
  COALESCE(ARRAY_AGG(DISTINCT course_section.term_id)
    FILTER (WHERE course_section.term_id IS NOT NULL),
    ARRAY[]::INT[])                           AS terms,
  COALESCE(ARRAY_AGG(DISTINCT course_section.term_id)
    FILTER (WHERE course_section.term_id IS NOT NULL
            AND course_section.enrollment_total < course_section.enrollment_capacity),
    ARRAY[]::INT[])                           AS terms_with_seats,
  COALESCE(ARRAY_AGG(DISTINCT materialized.prof_teaches_course.prof_id)
    FILTER (WHERE materialized.prof_teaches_course.prof_id IS NOT NULL),
    ARRAY[]::INT[])                           AS prof_ids,
  COALESCE(ARRAY_AGG(DISTINCT course_section.term_id)
    FILTER (WHERE course_section.is_online=True),
    ARRAY[]::INT[])                           AS terms_with_online_sections,
  COALESCE(TRIM(course.prereqs), '') != '' OR
    COALESCE(ARRAY_LENGTH(ARRAY_AGG(
      DISTINCT course_prerequisite.course_id)
      FILTER (WHERE course_prerequisite.course_id IS NOT NULL),
    1), 0) > 0                                AS has_prereqs,
  setweight(to_tsvector('simple', course.code), 'A') ||
  setweight(to_tsvector('simple', ARRAY_TO_STRING(REGEXP_MATCHES(
    course.code, '^(.+?)[0-9]'), '')), 'A') ||
  setweight(to_tsvector('simple', ARRAY_TO_STRING(REGEXP_MATCHES(course.code,
    '^[a-z|A-Z]+([0-9]+[a-z|A-Z]*)'), '')), 'A') ||
  setweight(to_tsvector('english', course.name), 'A') ||
  setweight(to_tsvector('simple', course.name), 'A') ||
  setweight(to_tsvector('english', COALESCE(course.description, '')), 'B') ||
  setweight(to_tsvector('simple', COALESCE(course.description, '')), 'B') ||
  setweight(to_tsvector('english',
    COALESCE(course.prereqs, '') || ' ' ||
    COALESCE(course.coreqs, '') || ' ' ||
    COALESCE(course.antireqs, '')), 'D') ||
  setweight(to_tsvector('simple',
    COALESCE(course.prereqs, '') || ' ' ||
    COALESCE(course.coreqs, '') || ' ' ||
    COALESCE(course.antireqs, '')), 'D')      AS document
FROM course
  LEFT JOIN course_prerequisite ON course_prerequisite.course_id = course.id
  LEFT JOIN course_section ON course_section.course_id = course.id
  LEFT JOIN materialized.prof_teaches_course ON materialized.prof_teaches_course.course_id = course.id
  LEFT JOIN materialized.course_rating ON materialized.course_rating.course_id = course.id
GROUP BY course.id, ratings, liked, easy, useful;

CREATE INDEX idx_course_search ON materialized.course_search_index USING GIN(document);

CREATE VIEW course_search_index AS
SELECT * FROM materialized.course_search_index;

CREATE FUNCTION refresh_section_meeting_views()
RETURNS TRIGGER AS $$
  BEGIN
    EXECUTE 'REFRESH MATERIALIZED VIEW materialized.course_rating;';
    EXECUTE 'REFRESH MATERIALIZED VIEW materialized.prof_rating;';
    EXECUTE 'REFRESH MATERIALIZED VIEW materialized.prof_teaches_course;';
    EXECUTE 'REFRESH MATERIALIZED VIEW materialized.course_search_index;';
    EXECUTE 'REFRESH MATERIALIZED VIEW materialized.prof_search_index;';
    RETURN NULL;
  END;
$$ LANGUAGE plpgsql;

CREATE FUNCTION course_search_tsquery(query TEXT)
RETURNS tsquery AS $$
  DECLARE
    cleaned TEXT;
    parsed tsquery;
  BEGIN
    IF query IS NULL OR BTRIM(query) = '' THEN
      RETURN ''::tsquery;
    END IF;

    BEGIN
      parsed := to_tsquery('simple', query);
      IF numnode(parsed) > 0 THEN
        RETURN parsed;
      END IF;
    EXCEPTION WHEN OTHERS THEN
      -- Fall back to raw user text below.
    END;

    cleaned := BTRIM(REGEXP_REPLACE(
      REGEXP_REPLACE(query,
        '\m(find|show|me|courses?|classes?|about|related|relating|on|for|of|the|a|an|to|in|with|that|cover|covers|covering|teach|teaches|teaching|discuss|discusses|discussing|what|which|are|is)\M',
        ' ',
        'gi'),
      '\s+',
      ' ',
      'g'));

    IF cleaned = '' THEN
      cleaned := BTRIM(query);
    END IF;

    BEGIN
      RETURN websearch_to_tsquery('english', cleaned);
    EXCEPTION WHEN OTHERS THEN
      RETURN plainto_tsquery('english', cleaned);
    END;
  END;
$$ LANGUAGE plpgsql STABLE;

CREATE FUNCTION search_courses(query TEXT, code_only BOOLEAN)
RETURNS SETOF course_search_index AS $$
  BEGIN
    IF code_only THEN
      RETURN QUERY
      SELECT * FROM course_search_index
        WHERE course_letters ILIKE query
      ORDER BY ratings DESC;
    ELSE
      RETURN QUERY
      WITH parsed AS (
        SELECT
          course_search_tsquery(query) AS tsq,
          BTRIM(REGEXP_REPLACE(LOWER(query), '[^a-z0-9]+', ' ', 'g')) AS normalized_query,
          REGEXP_REPLACE(LOWER(query), '[^a-z0-9]+', '', 'g') AS compact_query
      ), ranked AS (
        SELECT c.*, (
          ts_rank_cd(c.document, parsed.tsq) +
          CASE
            WHEN parsed.compact_query = LOWER(c.code) THEN 12.0
            WHEN parsed.normalized_query =
              BTRIM(REGEXP_REPLACE(LOWER(c.name), '[^a-z0-9]+', ' ', 'g')) THEN 10.0
            WHEN POSITION(parsed.normalized_query IN
              BTRIM(REGEXP_REPLACE(LOWER(c.name), '[^a-z0-9]+', ' ', 'g'))) > 0 THEN 6.0
            ELSE 0.0
          END
        )::REAL AS rank
        FROM course_search_index c, parsed
        WHERE numnode(parsed.tsq) > 0
          AND c.document @@ parsed.tsq
        UNION ALL
        SELECT c.*, 0.0::REAL AS rank
        FROM (
          SELECT DISTINCT unnest(p.course_ids) AS course_id
          FROM prof_search_index p, parsed
          WHERE numnode(parsed.tsq) > 0
            AND p.document @@ parsed.tsq
        ) prof_courses
          JOIN course_search_index c USING (course_id)
      ), deduped AS (
        SELECT DISTINCT ON (ranked.course_id) ranked.*
        FROM ranked
        ORDER BY ranked.course_id, ranked.rank DESC
      )
      SELECT
        course_id,
        code,
        name,
        course_letters,
        ratings,
        liked,
        easy,
        useful,
        terms,
        terms_with_seats,
        prof_ids,
        terms_with_online_sections,
        has_prereqs,
        document
      FROM deduped
      ORDER BY rank DESC, ratings DESC;
    END IF;
  END
$$ LANGUAGE plpgsql STABLE;

CREATE FUNCTION search_profs(query TEXT, code_only BOOLEAN)
RETURNS SETOF prof_search_index AS $$
  BEGIN
    IF code_only THEN
      RETURN QUERY
      SELECT DISTINCT * FROM (SELECT unnest(prof_ids) AS prof_id
        FROM course_search_index
        WHERE course_letters ILIKE query) course_profs
        LEFT JOIN prof_search_index USING (prof_id)
      ORDER BY ratings DESC;
    ELSE
      RETURN QUERY
      SELECT * FROM prof_search_index
        WHERE document @@ to_tsquery('simple', query)
      UNION
      SELECT DISTINCT * FROM (SELECT unnest(prof_ids) AS prof_id
        FROM course_search_index
        WHERE document @@ to_tsquery('simple', query)) course_profs
        LEFT JOIN prof_search_index USING (prof_id)
      ORDER BY ratings DESC;
    END IF;
  END;
$$ LANGUAGE plpgsql STABLE;

CREATE TRIGGER refresh_section_meeting
AFTER INSERT OR UPDATE OR DELETE ON section_meeting
FOR EACH STATEMENT
EXECUTE PROCEDURE refresh_section_meeting_views();

CREATE TRIGGER refresh_course_section
AFTER INSERT OR UPDATE OR DELETE ON course_section
FOR EACH STATEMENT
EXECUTE PROCEDURE refresh_section_meeting_views();

import { check, group } from "k6";
import { graphql } from "/src/graphql/common.js";
import { withLog } from "/src/util.js";

const COURSE_SEARCH_QUERY = `
query searchCourses($query: String!, $code_only: Boolean!) {
  search_courses(args: {query: $query, code_only: $code_only}, limit: 10) {
    code
    name
  }
}`;

export const options = {
  thresholds: {
    checks: ["rate==1.0"],
  },
};

const SEARCH_GROUPS = [
  {
    name: "topic and description queries",
    cases: [
      {
        query: "courses on network flow theory",
        expects: [hasCourseCode("co351")],
      },
      {
        query: "courses about bayes theorem",
        expects: [hasCourseCode("stat230")],
      },
      {
        query: "human computer interaction",
        expects: [hasAnyCourseCode(["cs449", "cs649", "mse343"])],
      },
      {
        query: "climate change",
        expects: [hasCourseNameContaining(["climate", "change"])],
      },
      {
        query: "environmental sustainability",
        expects: [hasCourseCode("envs105")],
      },
    ],
  },
  {
    name: "common course-name queries",
    cases: [
      {
        query: "operating systems",
        expects: [
          firstCourseNameIs("Operating Systems"),
          hasCourseCode("cs350"),
        ],
      },
      {
        query: "machine learning",
        expects: [hasCourseNameContaining(["machine", "learning"])],
      },
      {
        query: "artificial intelligence",
        expects: [hasAnyCourseCode(["cs486", "cs686"])],
      },
      {
        query: "computer networks",
        expects: [hasCourseCode("cs456")],
      },
      {
        query: "data structures",
        expects: [hasCourseCode("cs240")],
      },
      {
        query: "database systems",
        expects: [hasAnyCourseCode(["ece356", "ece656", "cs448", "cs648"])],
      },
      {
        query: "linear algebra",
        expects: [hasCourseNameIs("Linear Algebra")],
      },
      {
        query: "organic chemistry",
        expects: [hasCourseCode("chem264")],
      },
      {
        query: "microeconomics",
        expects: [hasCourseCode("econ101")],
      },
      {
        query: "public speaking",
        expects: [hasCourseCode("commst223")],
      },
      {
        query: "object oriented software development",
        expects: [hasCourseCode("cs246")],
      },
    ],
  },
  {
    name: "course code queries",
    cases: [
      {
        query: "CS 246",
        expects: [
          firstCourseCodeIs("cs246"),
          hasCourseCode("cs246"),
        ],
      },
      {
        query: "cs:* & 246:*",
        expects: [hasCourseCode("cs246")],
      },
      {
        query: "CO",
        codeOnly: true,
        expects: [allCourseCodesStartWith("co")],
      },
    ],
  },
];

function searchCourses(query, codeOnly = false) {
  return graphql(COURSE_SEARCH_QUERY, {query, code_only: codeOnly}, "");
}

function courseRows(response) {
  return response.json("data.search_courses") || [];
}

function normalize(value) {
  return (value || "").toLowerCase();
}

function hasCourseCode(code) {
  return {
    label: `finds ${code}`,
    predicate: (response) => courseRows(response).some(
      (course) => normalize(course.code) == code,
    ),
  };
}

function hasAnyCourseCode(codes) {
  const normalized = codes.map((code) => code.toLowerCase());
  return {
    label: `finds one of ${codes.join(", ")}`,
    predicate: (response) => courseRows(response).some(
      (course) => normalized.includes(normalize(course.code)),
    ),
  };
}

function hasCourseNameIs(name) {
  return {
    label: `finds ${name}`,
    predicate: (response) => courseRows(response).some(
      (course) => normalize(course.name) == name.toLowerCase(),
    ),
  };
}

function hasCourseNameContaining(words) {
  return {
    label: `finds name containing ${words.join(" ")}`,
    predicate: (response) => courseRows(response).some((course) => {
      const name = normalize(course.name);
      return words.every((word) => name.includes(word.toLowerCase()));
    }),
  };
}

function firstCourseCodeIs(code) {
  return {
    label: `ranks ${code} first`,
    predicate: (response) => normalize((courseRows(response)[0] || {}).code) == code,
  };
}

function firstCourseNameIs(name) {
  return {
    label: `ranks ${name} first`,
    predicate: (response) => normalize((courseRows(response)[0] || {}).name) == name.toLowerCase(),
  };
}

function allCourseCodesStartWith(prefix) {
  return {
    label: `only returns ${prefix.toUpperCase()} courses`,
    predicate: (response) => {
      const rows = courseRows(response);
      return rows.length > 0 && rows.every(
        (course) => normalize(course.code).startsWith(prefix),
      );
    },
  };
}

function checksFor(testCase) {
  const tests = {
    "status": (response) => response.status == 200,
    "no errors": (response) => !response.json("errors"),
    "has results": (response) => courseRows(response).length > 0,
  };

  for (const expectation of testCase.expects) {
    tests[expectation.label] = expectation.predicate;
  }

  return tests;
}

function runSearchCase(testCase) {
  check(
    searchCourses(testCase.query, testCase.codeOnly || false),
    withLog(checksFor(testCase)),
  );
}

export default function() {
  group("search", function() {
    for (const searchGroup of SEARCH_GROUPS) {
      group(searchGroup.name, function() {
        for (const testCase of searchGroup.cases) {
          group(testCase.query, function() {
            runSearchCase(testCase);
          });
        }
      });
    }
  });
}

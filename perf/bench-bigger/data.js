window.BENCHMARK_DATA = {
  "lastUpdate": 1796736791159,
  "repoUrl": "https://github.com/metacraft-labs/isonim-tui",
  "entries": {
    "isonim-tui Performance (Linux)": [
      {
        "commit": {
          "author": {
            "email": "zahary@gmail.com",
            "name": "zah",
            "username": "zah"
          },
          "committer": {
            "email": "noreply@github.com",
            "name": "GitHub",
            "username": "web-flow"
          },
          "distinct": true,
          "id": "fd1cb53d339a6fb24a28b12ea7081e774e755838",
          "message": "Merge pull request #12 from metacraft-labs/agents-to-dev-2026-11-08\n\nPromote agents to dev (2026-11-08)",
          "timestamp": "2026-12-04T09:58:49+02:00",
          "tree_id": "80ae7bf606e05bbf65eb00c5dd0f1a317778334e",
          "url": "https://github.com/metacraft-labs/isonim-tui/commit/fd1cb53d339a6fb24a28b12ea7081e774e755838"
        },
        "date": 1796371531948,
        "tool": "customBiggerIsBetter",
        "benches": [
          {
            "name": "DataTable scroll FPS",
            "value": 1689.8742733540626,
            "unit": "fps",
            "extra": "50 scrolls on 10000-row table; target>="
          },
          {
            "name": "Strip cache hit rate",
            "value": 98,
            "unit": "%",
            "extra": "200 steady-state DataTable scrolls (9800 hits / 10000 lookups); target>="
          },
          {
            "name": "Animation frame rate",
            "value": 3094.8573786558,
            "unit": "fps",
            "extra": "60-frame easing animation, virtual clock; target>="
          },
          {
            "name": "Input parser throughput",
            "value": 2458250.708795621,
            "unit": "events/s",
            "extra": "150000 events in 0.061019s (6.798674636370946 MB/s); target>="
          }
        ]
      },
      {
        "commit": {
          "author": {
            "email": "zahary@gmail.com",
            "name": "zah",
            "username": "zah"
          },
          "committer": {
            "email": "noreply@github.com",
            "name": "GitHub",
            "username": "web-flow"
          },
          "distinct": true,
          "id": "17503c889a67fbacf87457314edd4ddaba8120d7",
          "message": "Merge pull request #15 from metacraft-labs/agents-to-dev-2026-12-05\n\nPromote agents to dev (agents-to-dev-2026-12-05)",
          "timestamp": "2026-12-08T15:23:57+02:00",
          "tree_id": "cbd4dbafaa66438a652fdbae760fe9d67e332503",
          "url": "https://github.com/metacraft-labs/isonim-tui/commit/17503c889a67fbacf87457314edd4ddaba8120d7"
        },
        "date": 1796736790542,
        "tool": "customBiggerIsBetter",
        "benches": [
          {
            "name": "DataTable scroll FPS",
            "value": 905.2395263786798,
            "unit": "fps",
            "extra": "50 scrolls on 10000-row table; target>="
          },
          {
            "name": "Strip cache hit rate",
            "value": 98,
            "unit": "%",
            "extra": "200 steady-state DataTable scrolls (9800 hits / 10000 lookups); target>="
          },
          {
            "name": "Animation frame rate",
            "value": 2089.3547376118677,
            "unit": "fps",
            "extra": "60-frame easing animation, virtual clock; target>="
          },
          {
            "name": "Input parser throughput",
            "value": 1869951.131943752,
            "unit": "events/s",
            "extra": "150000 events in 0.080216s (5.171640665661698 MB/s); target>="
          }
        ]
      }
    ]
  }
}
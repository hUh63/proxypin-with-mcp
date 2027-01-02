part of 'mcp_server.dart';

/// `virtual_display` 工具 action 的**唯一常量表**：inputSchema 的 enum、description 里
/// 那段说明都由它生成，避免「handler 认识某个 action、enum 里却没有」这种不一致
/// （longpress_text / wait_gone_text 长期缺席，模型根本不会去用它们）。
const List<String> _vdActions = [
  'status',
  'apps',
  'start',
  'stop',
  'launch',
  'takeover',
  'resize',
  'tap',
  'double_tap',
  'longpress',
  'swipe',
  'key',
  'text',
  'screenshot',
  'dump_ui',
  'tap_text',
  'longpress_text',
  'wait_text',
  'wait_gone_text',
  'wait_change',
  'scripts',
  'run_script',
  'save_script',
  'run_status',
  'app_traffic',
  'back',
  'home',
  'recents',
  'scroll',
  'open_url',
  'unlock',
  'stayon',
  'overlay',
  'overlay_status',
];

/// `McpServer` 的工具定义表（从 mcp_server.dart 拆出，见 CHANGELOG v1.24.26）。
/// 纯静态数据，不依赖实例状态，故放在顶层函数里。
List<Map<String, dynamic>> _nativeToolsJson() {
  return [
      {
        'name': 'config_transaction',
        'description':
            'Apply several configuration changes as ONE transaction: ops run in order, any '
                'failure rolls the whole batch back to a snapshot, and the config file is '
                'written only once at the end (instead of one flushConfig per change). Each op '
                'is {"key": "<config json key>", "value": ...}; the value is normalised to the '
                'same type as the current one ("true" -> true, "50" -> 50) and the batch is '
                'rejected before anything is touched if a key is unknown or a type mismatches. '
                'dry_run=true validates and reports before/after without touching memory or '
                'disk; ops=[] returns the list of writable keys. Does NOT do system-proxy / VPN '
                'side effects - use set_config for those.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'ops': {
              'type': 'array',
              'description':
                  'Ordered list of {"key": "<config json key>", "value": ...}. '
                      'Empty array = list the writable keys.',
              'items': {
                'type': 'object',
                'properties': {
                  'key': {'type': 'string'},
                  'value': {},
                },
                'required': ['key'],
              },
            },
            'dry_run': {
              'type': 'boolean',
              'description': 'Validate only: report before/after, change nothing (default false)',
            },
          },
          'required': ['ops'],
        },
      },
      {
        'name': 'replay_matrix',
        'description':
            'Replay ONE captured request with several variants in a single call and compare '
                'them: each variant is {name, method, url, headers, body, timeout_ms} applied '
                'as an override on the captured flow (headers value null removes that header). '
                'Returns per variant: status, duration_ms, byte size, sha256 of the response '
                'body, plus identical / diff_stats / unified diff patch against the baseline '
                'variant (baseline = name or index, default the first). Concurrency is capped '
                '(default 4, max 8) so the target service is not flooded. Use it instead of '
                'N x (replay_request + compare).',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'request_id': {
              'type': 'string',
              'description': 'Flow id to replay (from flows / list_requests)',
            },
            'history_id': {
              'type': 'integer',
              'description': 'Replay from a saved history session instead of the live list',
            },
            'variants': {
              'type': 'array',
              'description': 'Variants to replay, applied as overrides on the captured request',
              'items': {
                'type': 'object',
                'properties': {
                  'name': {'type': 'string'},
                  'method': {'type': 'string'},
                  'url': {'type': 'string'},
                  'headers': {'type': 'object'},
                  'body': {'type': 'string'},
                  'timeout_ms': {'type': 'integer', 'minimum': 200, 'maximum': 120000},
                },
              },
            },
            'baseline': {
              'description': 'Variant name or index the others are diffed against (default 0)',
            },
            'diff': {
              'type': 'boolean',
              'description': 'Compute the unified diff against the baseline (default true)',
            },
            'max_diff_lines': {
              'type': 'integer',
              'minimum': 4,
              'maximum': 400,
              'description': 'Max patch lines per variant (default 60)',
            },
            'concurrency': {
              'type': 'integer',
              'minimum': 1,
              'maximum': 8,
              'description': 'How many variants replay at once (default 4)',
            },
            'timeout_ms': {
              'type': 'integer',
              'minimum': 200,
              'maximum': 120000,
              'description': 'Per-variant request timeout (default 30000)',
            },
          },
          'required': ['request_id', 'variants'],
        },
      },
      {
        'name': 'wait_for_flow',
        'description':
            'Block until a matching captured flow completes, then return that flow in one '
            'call. Subscribes to McpBridge flow events instead of polling: replace repeated '
            '300ms list_flows / flow polls after triggering a request with a single '
            'wait_for_flow call. Filters (all optional, AND-combined): url_contains '
            '(case-insensitive URL substring), status (e.g. 200 or "2xx"), json_path '
            '(JSONPath into the response body, e.g. "\$.data.token" — must match at least '
            'one value), since_id (only flows captured after this flow id). Returns '
            'matched:true + waited_ms + the same full flow object as `flow`, or '
            'matched:false on timeout.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'url_contains': {
              'type': 'string',
              'description': 'Case-insensitive substring of the request URL',
            },
            'status': {
              'type': 'string',
              'description': 'Response status code, e.g. "200" or "2xx"',
            },
            'json_path': {
              'type': 'string',
              'description': 'JSONPath into the decoded JSON response body',
            },
            'since_id': {
              'type': 'string',
              'description': 'Only consider flows captured after this flow id',
            },
            'timeout_ms': {
              'type': 'integer',
              'minimum': 50,
              'maximum': 120000,
              'description': 'Max time to wait in milliseconds (default 10000)',
            },
          },
        },
      },
      {
        'name': 'set_config',
        'description':
            'Update ProxyPin configuration (system proxy, SSL capture). Call this when ' 
            'the user wants to turn system-wide proxy or HTTPS decryption on or off, or ' 
            'change which hosts get captured.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'system_proxy': {
              'type': 'boolean',
              'description': 'Enable/Disable system proxy',
            },
            'ssl_capture': {
              'type': 'boolean',
              'description': 'Enable/Disable SSL capture (MITM)',
            },
            'vpn_http_proxy_notice': {
              'type': 'boolean',
              'description':
                  'Android only: whether the VPN advertises itself as an HTTP proxy. Disable it '
                      '(pure TUN) when apps inside a secondary user / app clone (work profile) '
                      'lose all network while the VPN is on - the system blocks those profiles '
                      'from reaching 127.0.0.1. HTTPS capture still works because the tunnel is '
                      're-established with CONNECT.',
            },
          },
        },
      },
      {
        'name': 'har',
        'description':
            'HAR (HTTP Archive) import / export. action=export writes captured traffic '
            'into a HAR file (hand it to Chrome DevTools, Charles or Postman); '
            'action=import loads a .har JSON string into the current session so you can '
            'inspect and replay it inside ProxyPin.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': ['export', 'import'],
              'description': 'export (default) or import',
            },
            'limit': {
              'type': 'integer',
              'minimum': 1,
              'maximum': 2000,
              'description': 'action=export: max requests to export (default 100)',
            },
            'request_ids': {
              'type': 'array',
              'items': {'type': 'string'},
              'description': 'action=export: specific request IDs to export',
            },
            'har_content': {
              'type': 'string',
              'description': 'action=import: HAR JSON content string',
            },
          },
          'required': ['action'],
        },
      },
      {
        'name': 'generate_code',
        'description':
            'Generate code for a specific request in Python, JavaScript, Go, Node.js or ' 
            'cURL. Call this when the user wants to reproduce a captured call in code; ' 
            'use get_curl when only a shell one-liner is needed.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'request_id': {
              'type': 'string',
              'description': 'The ID of the request',
            },
            'language': {
              'type': 'string',
              'description': 'Target language: python, js, go, nodejs, curl',
              'enum': ['python', 'js', 'go', 'nodejs', 'curl'],
            },
          },
          'required': ['request_id', 'language'],
        },
      },
      {
        'name': 'list_histories',
        'description':
            'List saved capture-history sessions (the desktop History tab / mobile history records), newest first. Call this when the user asks to analyze traffic from a previous capture session; take an entry id and pass it as history_id to get_history_requests. Each entry has id, name, requestCount, fileSize and createTime.',
        'inputSchema': {
          'type': 'object',
          'properties': {},
        },
      },
      {
        'name': 'start_proxy',
        'description':
            'Start the ProxyPin server on a specific port. Call this when the user wants ' 
            'to begin capturing, or right after stop_proxy; use get_proxy_status first if ' 
            'unsure whether it is already running.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'port': {
              'type': 'integer',
              'description': 'Port number (default 9099)',
            },
          },
        },
      },
      {
        'name': 'stop_proxy',
        'description':
            'Stop the ProxyPin proxy server and release the listening port. Call this when the user asks to stop '
                'capturing traffic, or before changing ports/config that require a restart.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'get_proxy_status',
        'description':
            'Get the current status of the proxy server (running, port, address, LAN ' 
            'mode). Call this when you need to know whether capture is active, or before ' 
            'starting and stopping it.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'clear_requests',
        'description':
            'Clear all captured requests (session history and UI list). Call this when ' 
            'the user wants a fresh start or to free memory; it discards data, so confirm ' 
            'unless the traffic is obviously disposable.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'confirm': {
              'type': 'boolean',
              'description':
                  'Official clear_session compatibility: if passed and not true, the call is '
                  'rejected. Optional — the app asks for confirmation in its UI anyway.',
            },
          },
        },
      },
      {
        'name': 'replay_request',
        'description':
            'Replay (resend) a captured HTTP request. Call this when the user wants to ' 
            'repeat a call, for example to reproduce a bug or to verify a fix after ' 
            'changing a script or a rewrite rule.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'request_id': {
              'type': 'string',
              'description': 'The ID of the request to replay',
            },
            'history_id': {
              'type': 'integer',
              'description':
                  'Saved session id from list_histories; omit to replay a live capture. '
                  'Same as the upstream replay_flow parameter.',
            },
          },
          'required': ['request_id'],
        },
      },
      {
        'name': 'diff_texts',
        'description':
            'Unified diff between two text blocks you already have in hand (two response '
            'bodies, two JSON payloads, two config snippets). Returns hunks with @@ headers, '
            '+/- lines and a one-line stats summary — no need to fetch flows or do the '
            'comparison yourself. Supports ignore_case / ignore_whitespace / '
            'ignore_trailing_whitespace / ignore_blank_lines / ignore_comments / '
            'ignore_numbers / ignore_line_pattern (regex for lines to skip) / context_lines.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'left': {'type': 'string', 'description': 'The original text'},
            'right': {'type': 'string', 'description': 'The changed text'},
            'ignore_case': {'type': 'boolean'},
            'ignore_whitespace': {'type': 'boolean'},
            'ignore_trailing_whitespace': {'type': 'boolean'},
            'ignore_blank_lines': {'type': 'boolean'},
            'ignore_comments': {'type': 'boolean'},
            'ignore_numbers': {'type': 'boolean', 'description': 'Treat all numbers as equal (#) when comparing'},
            'ignore_line_pattern': {'type': 'string', 'description': 'Regex: lines matching it are ignored (e.g. timestamps/ids)'},
            'context_lines': {
              'type': 'integer',
              'description': 'Context lines around each change (default 3; 1 for very large texts)',
            },
            'max_lines': {
              'type': 'integer',
              'description': 'Cap the patch to this many lines (default 400; raise it if you need the full patch)',
            },
          },
          'required': ['left', 'right'],
        },
      },
      {
        'name': 'get_json_path',
        'description':
            'Extract values out of a JSON document with a tiny path syntax, '
            '`a.b[0].c` or `a.b[*].c` (a leading dollar sign is optional, `[*]` iterates an array '
            'or object). Pass `text` for a JSON string you already hold, or `flow_id` '
            '+ `side` to read a captured body directly. Use this instead of pulling a '
            'multi-MB body and parsing it yourself — one call returns just the values.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'path': {
              'type': 'string',
              'description': r'Path such as data.items[0].id or $.data.items[*].name',
            },
            'text': {'type': 'string', 'description': 'JSON text to query'},
            'flow_id': {
              'type': 'string',
              'description': 'Captured flow id (alternative to text)',
            },
            'side': {
              'type': 'string',
              'enum': ['response', 'request'],
              'description': 'Which side of the flow to read (default: response)',
            },
          },
          'required': ['path'],
        },
      },
      {
        'name': 'text_stats',
        'description':
            'Structural statistics for a text block: line count, blank lines, characters, '
            'UTF-8 bytes, longest line (number + length), average line length, newline style '
            '(lf / crlf / cr / mixed), trailing blank lines, lines ending with whitespace and '
            'max indentation. Use it instead of counting by hand when you need to describe or '
            'validate a payload — one call, exact numbers.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'text': {'type': 'string', 'description': 'The text to analyse'},
            'top_words': {
              'type': 'integer',
              'description':
                  'Also return the N most frequent identifiers ([A-Za-z_][A-Za-z0-9_]{2,}). '
                  'Default 0 = skip. No cap — ask for what you need.',
            },
          },
          'required': ['text'],
        },
      },
      {
        'name': 'diff_three_way',
        'description':
            'Three-way merge/diff between a common base and two edited versions (base / mine / '
            'theirs), the same region model the in-app merge page uses. Returns how many regions '
            'conflict, a per-region summary, and optionally the composed result. Use it to decide '
            'whether two competing changes can be auto-merged before writing anything.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'base': {'type': 'string', 'description': 'The common ancestor text'},
            'mine': {'type': 'string', 'description': 'Your version'},
            'theirs': {'type': 'string', 'description': 'The other version'},
            'markers': {
              'type': 'boolean',
              'description':
                  'Wrap conflicts in git-style <<<<<<< ======= >>>>>>> markers (default false)',
            },
            'include_result': {
              'type': 'boolean',
              'description': 'Return the composed text (default true)',
            },
            'preview_lines': {
              'type': 'integer',
              'description': 'How many lines of each region to preview (default 6)',
            },
          },
          'required': ['base', 'mine', 'theirs'],
        },
      },
      // ==================== 统一流量入口（替代 11 个细粒度工具） ====================
      // 官方上游把「列流量 / 搜流量 / 看详情 / 取 body / 取 WS 帧 / 导出 curl」拆成
      // 6 个工具，fork 又各有一套（get_recent_requests / search_requests /
      // get_request_details / get_curl / get_history_requests）——12 个名字里
      // 真正的区别只有「侧重点」和「分页参数名」。这里收敛成两个入口：
      // `flows` 负责「找」，`flow` 负责「取」，参数名统一（offset/limit/id/redact），
      // 官方那套参数（history_id / redact / include_binary）一个不落地实现了。
      {
        'name': 'stats',
        'description':
            'Traffic statistics in one entry point. scope=summary (default) aggregates recent '
            'flows into totals / success / fail / pending plus top domains and paths — far '
            'cheaper than pulling hundreds of flows. scope=all gives method / status / domain '
            '/ size distributions for everything captured. scope=domain (with `domain`) '
            'summarises one host. Runtime metrics (memory, QPS) stay in get_performance_metrics.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'scope': {
              'type': 'string',
              'enum': ['summary', 'all', 'domain'],
              'description': 'What to aggregate (default: summary)',
            },
            'domain': {'type': 'string', 'description': 'Host substring (scope=domain / summary)'},
            'limit': {
              'type': 'integer',
              'description': 'How many recent flows to analyze (default 500)',
            },
            'top_n': {'type': 'integer', 'description': 'Entries per bucket (default 8)'},
          },
        },
      },
      {
        'name': 'device',
        'description':
            'Drive the connected Android device (needs the accessibility service). One entry, '
            '`action` selects what to do: screenshot | dump_ui | activity | tap {x,y} | '
            'long_press {x,y,duration?} | swipe {x1,y1,x2,y2,duration?} | input {text} | '
            'key {keycode} | settings (open the accessibility settings page). '
            'Coordinates are screen pixels.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': [
                'screenshot', 'dump_ui', 'activity', 'tap', 'long_press',
                'swipe', 'input', 'key', 'settings'
              ],
              'description': 'What to do',
            },
            'x': {'type': 'number', 'description': 'tap / long_press x'},
            'y': {'type': 'number', 'description': 'tap / long_press y'},
            'x1': {'type': 'number', 'description': 'swipe start x'},
            'y1': {'type': 'number', 'description': 'swipe start y'},
            'x2': {'type': 'number', 'description': 'swipe end x'},
            'y2': {'type': 'number', 'description': 'swipe end y'},
            'duration': {'type': 'integer', 'description': 'long_press / swipe duration in ms'},
            'text': {'type': 'string', 'description': 'input text'},
            'keycode': {'type': 'integer', 'description': 'Android key code'},
            'clickable_only': {
              'type': 'boolean',
              'description': 'dump_ui: only return clickable nodes',
            },
            'package_filter': {
              'type': 'string',
              'description': 'dump_ui: only nodes from this package',
            },
            'compact': {
              'type': 'boolean',
              'description': 'dump_ui: skip pure layout nodes (no text, not clickable/scrollable). '
                  'Default true — the full tree is 3x bigger and rarely more useful',
            },
            'res_id': {
              'type': 'boolean',
              'description': 'dump_ui: also return hex resource ids (default false, costs a lookup per node)',
            },
          },
          'required': ['action'],
        },
      },
      {
        'name': 'virtual_display',
        'description':
            'Hidden virtual screen (Android, needs Shizuku or root): run a target app on a display '
            'the user cannot see, so the phone stays usable while the app keeps running in the '
            'background — traffic is still captured by the proxy. One entry, `action` selects: '
            'status | apps {filter} (installed packages that can be launched) | start {width,height,dpi} | '
            'stop | launch {package} | takeover {package} (move the app back to the real screen) | '
            'resize {width,height,dpi} | tap {x,y} | double_tap {x,y} (two taps ~90ms apart) | '
            'longpress {x,y} | swipe {x1,y1,x2,y2,duration_ms} | '
            'key {keycode} | text {text} | screenshot | dump_ui (accessibility tree of the hidden '
            'display — much cheaper than reading a screenshot) | tap_text {text} (find a control by '
            'its label and tap its centre — no pixel guessing) | longpress_text {text} (long-press the '
            'control whose label matches — context menus / drag handles) | scripts (saved automation scripts) | '
            'wait_text {text, timeout_ms} (poll the hidden screen until a label shows up — far cheaper '
            'than the model polling dump_ui) | wait_gone_text {text, timeout_ms} (wait until a label '
            'disappears, e.g. a loading toast) | wait_change {timeout_ms} (poll until the screen differs '
            'from now — use it right after a tap instead of a fixed sleep) | '
            'run_script {script|name, timeout_ms, background} (background:true returns an `id`; poll progress/result with '
            'run_status {id}; one step per line: launch / takeover / '
            'wait / wait_text / wait_change / wait_gone_text (wait until a label disappears, e.g. a loading '
            'toast) / tap_text / longpress_text / tap / double_tap / longpress / swipe / text / key / back / '
            'home / recents / scroll / open_url / shot / stop / overlay {on|off} (cross-app floating window) '
            '/ expect_request {urlPart, timeout_ms} '
            '(assert that the app really sent a request after your tap) / '
            'expect_status {code|Nxx, urlPart, timeout_ms} (wait until a matching request actually gets that '
            'status) / text_from_request {urlPart, regex} (pull a value out of the newest matching response, '
            'e.g. a 6-digit SMS code, and type it into the focused field) / '
            'set {name, urlPart, regex} (store that value in a script variable instead of typing it) / '
            'assert_text {text} (assert the accessibility tree currently contains this label — '
            'distinguishes "tree unreadable" from "not present") | '
            'save_script {name, script} | back | home | recents (navigation inside the hidden screen) | '
            'scroll {direction} (down/up/left/right) | open_url {url} (open a link via Intent, the app '
            'never has to come to the foreground) | app_traffic {limit} (requests the hidden app made, '
            'marked virtualDisplay only) | run_status {id} (progress/result of a background run_script, newest first when '
            'id omitted) | unlock (dismiss keyguard when status reports locked:true) | stayon. '
            'status/start/unlock return locked:true when the phone screen is locked — call unlock '
            'first, or the hidden display may be blank. '
            'Coordinates are pixels of the virtual display (see status for its size). '
            'tap / double_tap / longpress need x and y, swipe needs x1,y1,x2,y2, key needs '
            'keycode and text needs a non-empty text — a missing one is an error, never a '
            'silent tap at (0,0). A failed command carries the host reason in `error`. '
            'run_script also returns `captured`: the requests the hidden app made while the script ran, with '
            'costMs each. app_traffic adds byStatus (2xx/3xx/4xx/5xx/pending) and slowestMs.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': _vdActions,
              'description': 'What to do',
            },
            'direction': {
              'type': 'string',
              'enum': ['down', 'up', 'left', 'right'],
              'description': 'scroll: which way the content moves (down = show what is below)',
            },
            'url': {
              'type': 'string',
              'description': 'open_url: http(s) or deep link to open inside the hidden screen',
            },
            'width': {'type': 'integer', 'description': 'start / resize: display width (default 720)'},
            'height': {'type': 'integer', 'description': 'start / resize: display height (default 1280)'},
            'dpi': {'type': 'integer', 'description': 'start / resize: display density (default 320)'},
            'package': {'type': 'string', 'description': 'launch / takeover: package name'},
            'filter': {'type': 'string', 'description': 'apps: match app name or package (substring)'},
            'x': {'type': 'number', 'description': 'tap x'},
            'y': {'type': 'number', 'description': 'tap y'},
            'x1': {'type': 'number', 'description': 'swipe start x'},
            'y1': {'type': 'number', 'description': 'swipe start y'},
            'x2': {'type': 'number', 'description': 'swipe end x'},
            'y2': {'type': 'number', 'description': 'swipe end y'},
            'duration_ms': {
              'type': 'integer',
              'description': 'swipe: gesture duration in ms (default 300; larger = slower drag)',
            },
            'id': {'type': 'string', 'description': 'run_status: id returned by background run_script'},
            'limit': {'type': 'integer', 'description': 'app_traffic: how many requests to return (default 20)'},
            'keycode': {'type': 'integer', 'description': 'key: Android key code'},
            'text': {'type': 'string', 'description': 'text / tap_text: characters to type, or the label to find'},
            'include_image': {
              'type': 'boolean',
              'description': 'screenshot: return base64 PNG (default false = size only)',
            },
            'max_width': {
              'type': 'integer',
              'description': 'screenshot: downscale PNG to this width before base64 (smaller payload)',
            },
            'clickable_only': {
              'type': 'boolean',
              'description': 'dump_ui: only return clickable nodes',
            },
            'package_filter': {
              'type': 'string',
              'description': 'dump_ui: only nodes from this package',
            },
            'compact': {
              'type': 'boolean',
              'description': 'dump_ui: skip pure layout nodes (no text, not clickable/scrollable). '
                  'Default true — the full tree is 3x bigger and rarely more useful',
            },
            'res_id': {
              'type': 'boolean',
              'description': 'dump_ui: also return hex resource ids (default false, costs a lookup per node)',
            },
            'enabled': {
              'type': 'boolean',
              'description': 'stayon: keep the screen awake (default true)',
            },
            'script': {
              'type': 'string',
              'description': 'run_script / save_script: script body, one step per line '
                  '(e.g. "launch com.tencent.mm\\nwait_text 微信\\ntap_text 搜索\\ntext hi\\nkey 66")',
            },
            'name': {
              'type': 'string',
              'description': 'run_script / save_script: saved script name',
            },
            'timeout_ms': {
              'type': 'integer',
              'description': 'run_script / wait_text: total timeout in ms (default 60000 / 8000)',
            },
            'background': {
              'type': 'boolean',
              'description': 'run_script: return immediately with an id; poll run_status {id} for progress/result',
            },
            'on': {
              'type': 'boolean',
              'description': 'overlay: true (default) shows the cross-app floating window, false closes it',
            },
            'fps': {
              'type': 'integer',
              'description': 'overlay: stream frame rate (1-240, default 60)',
            },
          },
          'required': ['action'],
        },
      },
      {
        'name': 'compare',
        'description':
            'Compare two captured flows. mode=patch (default) diffs the request or response '
            'BODY and returns a unified patch plus stats; mode=meta compares status / headers / '
            'timing side by side. Pass history_id to read from a saved session. '
            'ignore_case / ignore_whitespace make the body diff tolerant of formatting noise.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'id_a': {'type': 'string', 'description': 'First flow id'},
            'id_b': {'type': 'string', 'description': 'Second flow id'},
            'mode': {
              'type': 'string',
              'enum': ['patch', 'meta'],
              'description': 'patch = body diff (default), meta = header/status comparison',
            },
            'side': {
              'type': 'string',
              'enum': ['request', 'response'],
              'description': 'Which side to diff in mode=patch (default response)',
            },
            'history_id': {
              'type': 'integer',
              'description': 'Read both flows from this saved session',
            },
            'ignore_case': {'type': 'boolean'},
            'ignore_whitespace': {'type': 'boolean'},
          },
          'required': ['id_a', 'id_b'],
        },
      },
      {
        'name': 'flows',
        'description':
            'Find captured flows — the single entry point for listing, searching and '
            'reading saved sessions. Omit `history_id` for the live buffer; pass it to read '
            'a saved session (see list_histories). Pass `keyword` to full-text search '
            'request/response bodies (`side` = both|request|response), or `query` / '
            '`url_filter` to match the URL; combine with method / domain / host / status / '
            'duration filters, or `app` to scope to one application. Returns newest first with {count, requests}.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'history_id': {
              'type': 'integer',
              'description': 'Saved session id from list_histories; omit for live capture',
            },
            'keyword': {
              'type': 'string',
              'description': 'Full-text search inside request/response bodies',
            },
            'query': {'type': 'string', 'description': 'Alias of url_filter (URL substring)'},
            'url_filter': {'type': 'string', 'description': 'URL substring filter'},
            'side': {
              'type': 'string',
              'enum': ['both', 'request', 'response'],
              'description': 'Which side to search with keyword (default both)',
            },
            'domain': {'type': 'string', 'description': 'Host substring filter'},
            'host': {'type': 'string', 'description': 'Alias of domain'},
            'method': {'type': 'string', 'description': 'HTTP method, e.g. GET'},
            'status_code': {'type': 'string', 'description': 'Exact status code (200)'},
            'status_from': {'type': 'integer'},
            'status_to': {'type': 'integer'},
            'header_search': {'type': 'string', 'description': 'Substring in header names/values'},
            'request_body_search': {'type': 'string'},
            'response_body_search': {'type': 'string'},
            'min_duration': {'type': 'integer', 'description': 'Minimum duration (ms)'},
            'max_duration': {'type': 'integer', 'description': 'Maximum duration (ms)'},
            'since_time': {
              'type': 'string',
              'description': 'Lower time bound: ISO time (2024-05-01T10:00:00) or '
                  'epoch ms (1700000000000)',
            },
            'since_ms': {
              'type': 'integer',
              'description': 'Alias of since_time as epoch milliseconds',
            },
            'end_time': {
              'type': 'string',
              'description': 'Upper time bound: ISO time or epoch ms',
            },
            'since_id': {'type': 'string', 'description': 'Incremental poll: only flows newer than this id'},
            'app': {
              'type': 'string',
              'description': 'Only flows from this app: package name or app name substring '
                  '(e.g. com.tencent.mm, WeChat)',
            },
            'virtual_display': {
              'type': 'boolean',
              'description': 'true: only flows from the hidden virtual screen; '
                  'false: exclude them (omit for all)',
            },
            'source_device': {
              'type': 'string',
              'description': 'Only flows pushed from a device via quick share: "local" for '
                  'this machine, otherwise a device name substring (see sourceDevice in results)',
            },
            'page': {'type': 'integer', 'description': 'Page index, 0-based (default 0)'},
            'offset': {'type': 'integer', 'description': 'Item offset; overrides page'},
            'limit': {'type': 'integer', 'description': 'Items per page (default 20)'},
            'compact': {
              'type': 'boolean',
              'description': 'Metadata only (no headers/body) — much cheaper',
            },
          },
        },
      },
      {
        'name': 'flow',
        'description':
            'Read one captured flow. `part` selects what you get back: meta (url/method/'
            'status/headers/timing), body (request and/or response body, pageable with '
            'offset/limit), messages (WebSocket frames), curl (runnable command), or all '
            '(default: metadata + inline body preview, like the detail view). '
            'Pass history_id for a saved session; redact=false returns Authorization/Cookie '
            'unmasked when redaction is enabled in the app.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'id': {'type': 'string', 'description': 'Flow id (request_id also accepted)'},
            'history_id': {
              'type': 'integer',
              'description': 'Saved session id; omit for live capture',
            },
            'part': {
              'type': 'string',
              'enum': ['all', 'meta', 'body', 'messages', 'curl'],
              'description': 'Which view to return (default all)',
            },
            'side': {
              'type': 'string',
              'enum': ['both', 'request', 'response'],
              'description': 'Body side for part=body (default both)',
            },
            'offset': {'type': 'integer', 'description': 'Body/frame offset (default 0)'},
            'limit': {'type': 'integer', 'description': 'Body bytes or frame count'},
            'redact': {
              'type': 'boolean',
              'description': 'Mask Authorization/Cookie; default follows the app setting',
            },
            'include_binary': {
              'type': 'boolean',
              'description': 'part=messages: include binary frames as base64 (default false)',
            },
          },
          'required': ['id'],
        },
      },
      // ==================== 合并入口（替代 20 个细粒度工具） ====================
      // 这些资源各有 3~6 个 CRUD 动作。拆成独立工具时，模型要在一百多条里
      // 逐条比对「哪个是 list、哪个是 create」；合成一个 `action` 枚举后
      // 同名参数只声明一次，tools/list 的体积和选择成本都降下来。
      // 旧工具名**仍然可用**（服务端做别名重写），只是不再出现在列表里。
      {
        'name': 'environment',
        'description':
            'Script environment variables and named environments — one entry point. '
            'Variables are referenced inside requests as {{name}}. '
            'action: list (default) | create {name} | remove {environment_id} | '
            'set_active {environment_id, empty string deactivates} | '
            'set_variable {key, value, environment_id?, null value deletes} | '
            'toggle_variables {enabled}.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': [
                'list', 'create', 'remove', 'set_active', 'set_variable',
                'toggle_variables'
              ],
              'description': 'What to do (default: list)',
            },
            'environment_id': {
              'type': 'string',
              'description': 'Environment id (remove / set_active / set_variable)',
            },
            'name': {'type': 'string', 'description': 'Environment name (create)'},
            'key': {'type': 'string', 'description': 'Variable name (set_variable)'},
            'value': {
              'type': 'string',
              'description': 'Variable value; null deletes it (set_variable)',
            },
            'enabled': {
              'type': 'boolean',
              'description': 'Enable/disable {{var}} substitution (toggle_variables)',
            },
          },
        },
      },
      {
        'name': 'weak_network',
        'description':
            'Simulate a poor network (bandwidth limit, latency, jitter, packet loss, '
            'offline) — rules and custom profiles in one entry point. '
            'action: list (default) | add {url_pattern, profile_id} | '
            'remove {url_pattern} | toggle {enabled} | '
            'add_profile {name, upload_kbps?, download_kbps?, request_latency_ms?, '
            'response_latency_ms?, jitter_ms?, loss_rate?, offline?}.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': ['list', 'add', 'remove', 'toggle', 'add_profile'],
              'description': 'What to do (default: list)',
            },
            'url_pattern': {
              'type': 'string',
              'description': 'URL pattern to match (supports wildcard *)',
            },
            'profile_id': {
              'type': 'string',
              'description':
                  'Preset profile id (weak / slow / g2 / g3 / g4 / g5 / subway / '
                  'flightWifi) or an id from add_profile',
            },
            'enabled': {
              'type': 'boolean',
              'description': 'true to enable, false to disable (toggle)',
            },
            'name': {'type': 'string', 'description': 'Profile name (add_profile)'},
            'upload_kbps': {'type': 'integer', 'description': 'Upload limit kbps (null = unlimited)'},
            'download_kbps': {'type': 'integer', 'description': 'Download limit kbps (null = unlimited)'},
            'request_latency_ms': {'type': 'integer', 'description': 'Request latency ms'},
            'response_latency_ms': {'type': 'integer', 'description': 'Response latency ms'},
            'jitter_ms': {'type': 'integer', 'description': 'Jitter ms'},
            'loss_rate': {'type': 'number', 'description': 'Packet loss 0.0-1.0'},
            'offline': {'type': 'boolean', 'description': 'Simulate offline'},
          },
        },
      },
      {
        'name': 'scripts',
        'description':
            'Read or modify the capture scripts attached to URL patterns. '
            'action: list (default) → all scripts with their url patterns | '
            'update {name, url_pattern, script_content} → create or overwrite '
            '(JavaScript with onRequest / onResponse).',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': ['list', 'update'],
              'description': 'What to do (default: list)',
            },
            'name': {'type': 'string', 'description': 'Script name (update)'},
            'url_pattern': {
              'type': 'string',
              'description': 'URL pattern to match, wildcard * supported (update)',
            },
            'script_content': {
              'type': 'string',
              'description': 'JavaScript source with onRequest / onResponse (update)',
            },
          },
        },
      },
      {
        'name': 'breakpoint',
        'description':
            'Pause traffic for manual inspection: list pending paused flows, approve '
            '(optionally rewriting method/url/headers/body), reject, or toggle the '
            'breakpoint switch globally. '
            'action: list (default) | approve {request_id, method?, url?, headers?, '
            'body?} | reject {request_id, reason?} | toggle {enabled}.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': ['list', 'approve', 'reject', 'toggle'],
              'description': 'What to do (default: list)',
            },
            'request_id': {'type': 'string', 'description': 'Paused flow id (approve / reject)'},
            'method': {'type': 'string', 'description': 'approve: rewrite the method'},
            'url': {'type': 'string', 'description': 'approve: rewrite the URL'},
            'headers': {
              'type': 'object',
              'description': 'approve: replace all headers (name -> value or [values])',
            },
            'body': {'type': 'string', 'description': 'approve: replace the request body'},
            'reason': {'type': 'string', 'description': 'Rejection reason (reject)'},
            'enabled': {'type': 'boolean', 'description': 'Global breakpoint switch (toggle)'},
          },
        },
      },
      {
        'name': 'websocket',
        'description':
            'Inspect and release WebSocket frames that were held for editing. '
            'action: list (default) → paused frames | '
            'resume {frame_id, payload?} → forward (optionally with a new payload) | '
            'abort {frame_id, reason?} → drop the frame.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': ['list', 'resume', 'abort'],
              'description': 'What to do (default: list)',
            },
            'frame_id': {'type': 'string', 'description': 'Paused frame id (resume / abort)'},
            'payload': {'type': 'string', 'description': 'Replacement payload (resume)'},
            'reason': {'type': 'string', 'description': 'Abort reason (abort)'},
          },
        },
      },
      {
        'name': 'apply_patch_to_text',
        'description':
            'Apply a unified diff to a text block and get the result back. Pure and '
            'side-effect free — use it to verify a patch you generated before touching '
            'any flow. Fails loudly when hunks do not match (returns applied/failed lists).',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'text': {'type': 'string', 'description': 'The original text'},
            'patch': {'type': 'string', 'description': 'Unified diff (@@ hunks)'},
          },
          'required': ['text', 'patch'],
        },
      },
      {
        'name': 'patch_flow_body',
        'description':
            'Apply a unified diff to a captured flow body. Dry-run by default (apply=false) '
            'returns the patched text so you can check it before touching anything; with '
            'apply=true the flow body is rewritten in place (Content-Encoding stripped, '
            'Content-Length fixed). Useful for "what if this line were different" checks '
            'combined with replay_request.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'id': {'type': 'string', 'description': 'Flow id (request_id)'},
            'patch': {'type': 'string', 'description': 'Unified diff (@@ hunks)'},
            'side': {'type': 'string', 'enum': ['response', 'request']},
            'apply': {
              'type': 'boolean',
              'description': 'false (default) = preview only; true = write into the flow',
            },
            'preview_chars': {
              'type': 'integer',
              'description': 'How much of the patched body to return (default 20000, 0 = none)',
            },
          },
          'required': ['id', 'patch'],
        },
      },
      {
        'name': 'diff_flow_to_text',
        'description':
            'Compare a captured flow body against a text block you already have '
            '(the expected JSON, the previous response, a fixture). Saves you from '
            'fetching the body first and then calling diff_texts — one call, one patch.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'id': {'type': 'string', 'description': 'Flow id (request_id)'},
            'text': {'type': 'string', 'description': 'The text to compare against'},
            'side': {'type': 'string', 'enum': ['response', 'request']},
            'ignore_case': {'type': 'boolean'},
            'ignore_whitespace': {'type': 'boolean'},
            'ignore_trailing_whitespace': {'type': 'boolean'},
            'ignore_blank_lines': {'type': 'boolean'},
            'ignore_comments': {'type': 'boolean'},
            'ignore_numbers': {'type': 'boolean', 'description': 'Treat all numbers as equal (#) when comparing'},
            'ignore_line_pattern': {'type': 'string', 'description': 'Regex: lines matching it are ignored (e.g. timestamps/ids)'},
            'context_lines': {
              'type': 'integer',
              'description': 'Context lines around each change (default 3; 1 for very large texts)',
            },
            'max_lines': {
              'type': 'integer',
              'description': 'Cap the patch to this many lines (default 400; raise it if you need the full patch)',
            },
          },
          'required': ['id', 'text'],
        },
      },
      {
        'name': 'get_reachability_probes',
        'description':
            'Read the ICMP reachability probe log: which addresses the VPN ping path '
            'actually probed, whether they replied, and how long it took. Call this when '
            'the user asks why a ping got no reply. Note the probe is fail-open: a host '
            'that blocks ICMP still counts as reachable, so a `false` here means we '
            'really got "destination unreachable", not just a timeout.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'limit': {
              'type': 'integer',
              'description': 'How many recent records to return (default 30, max 100)',
            },
            'only_unreachable': {
              'type': 'boolean',
              'description': 'Return only addresses that did not reply',
            },
          },
        },
      },
      {
        'name': 'inspect',
        'description':
            'Analysis over captured traffic — pick one with `action`:\n'
            '  similar {request_id} — other calls to the same endpoint (same URL pattern '
            'and method);\n'
            '  endpoints [domain] — unique API surface grouped by host and path;\n'
            '  sensitive [request_id, search_body] — hunt for passwords / API keys / '
            'tokens / private keys / phone numbers / ID cards (defaults to the recent 100 '
            'flows);\n'
            '  cookies [domain | request_id] — cookie analysis: names, values, HttpOnly, '
            'Secure, domains.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': ['similar', 'endpoints', 'sensitive', 'cookies'],
              'description': 'What to analyse',
            },
            'request_id': {
              'type': 'string',
              'description': 'similar / sensitive / cookies: reference flow id',
            },
            'domain': {
              'type': 'string',
              'description': 'endpoints / cookies: domain filter',
            },
            'domain_filter': {
              'type': 'string',
              'description': 'Alias of domain (endpoints)',
            },
            'search_body': {
              'type': 'boolean',
              'description': 'sensitive: also search request bodies (default true)',
            },
            'limit': {
              'type': 'integer',
              'minimum': 1,
              'maximum': 2000,
              'description': 'similar: max results (default 10)',
            },
          },
          'required': ['action'],
        },
      },
      // ==================== Breakpoint Debugging Tools (1.3.1+) ====================
      // ==================== Weak Network Simulation Tools (1.3.1+) ====================
      // ==================== Environment Variable Tools (1.3.1+) ====================
      // ==================== Device Control Tools (Android only) ====================
      {
        'name': 'get_device_info',
        'description':
            'Get Android device info (model, brand, Android version, WiFi IP, root and ' 
            'accessibility status). Call this first when device automation is needed: the ' 
            'root / accessibility / Shizuku / Dhizuku readiness flags tell you which device tools will actually ' 
            'work.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'shell',
        'description':
            'Execute a shell command on the device, optionally with root, Shizuku or ' 
            'Dhizuku. Call this when the user needs something the dedicated tools do not ' 
            'cover; it is powerful, so keep commands narrow and reversible.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'command': {
              'type': 'string',
              'description': 'Shell command to execute',
            },
            'use_su': {
              'type': 'boolean',
              'description': 'Use root (su) for execution (default false)',
            },
            'mode': {
              'type': 'string',
              'enum': ['auto', 'root', 'shizuku', 'dhizuku'],
              'description':
                  'Permission mode: root=su, shizuku=Shizuku service, dhizuku=Dhizuku device owner, auto=pick best available (default auto)',
            },
            'timeout_ms': {
              'type': 'integer',
              'description': 'Timeout in milliseconds (default 10000)',
            },
          },
          'required': ['command'],
        },
      },
      // ==================== WebSocket Message Tools (v1.6.0+) ====================
      {
        'name': 'diagnose_capture',
        'description':
            'Run a read-only self-check of the capture pipeline: whether the proxy server is running, '
                'whether the system proxy points at this app, whether the CA certificate is trusted, '
                'and whether any traffic arrived recently. Returns structured findings plus actionable '
                'suggestions. Call this first when the user says requests cannot be captured, pages fail '
                'to load, or traffic suddenly stops.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'get_quic_sessions',
        'description':
            'List QUIC/HTTP-3 connections observed by the passive VPN probe, with per-session '
                'metadata (SNI host, QUIC version, remote endpoint, packet/byte counts, last-seen) and '
                'a rolling 10-minute traffic timeline. Also reports how many TLS key-log entries have '
                'been imported and, for sessions whose keys are available, a preview of decrypted '
                '1-RTT stream data. HTTP/3 HEADERS are decoded with QPACK (static + dynamic table; '
                'dynamic table state is reconstructed per connection from the QPACK encoder stream) '
                'and returned as structured headers. Call this when the user asks which apps/domains '
                'use QUIC, why a QUIC connection cannot be decrypted, or wants an overview of QUIC '
                'traffic.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'host_filter': {
              'type': 'string',
              'description': 'Only return sessions whose SNI host contains this text (optional)',
            },
            'limit': {
              'type': 'integer',
              'minimum': 1,
              'maximum': 2000,
              'description': 'Maximum number of sessions to return (default 50)',
            },
          },
        },
      },
      {
        'name': 'get_security_audit',
        'description':
            'Run the passive security self-audit over already-captured traffic: flags cleartext '
                'HTTP, leaked secrets/tokens, cookies missing Secure/HttpOnly, missing security '
                'response headers, verbose server fingerprints, over-permissive CORS, unsigned or '
                'expiring JWTs, plus two injection traces visible in the responses themselves — '
                'database error messages echoed back (sqli) and request parameters reflected into '
                'HTML without encoding (xss). Every check is passive and read-only: it only inspects '
                'traffic you already captured and never sends requests, injects payloads or probes '
                'targets. Returns counts per severity and per category, plus the matched issues with '
                'fix suggestions. Call this when the user asks whether the captured API has security '
                'problems, whether input handling looks unsafe, or wants a security review of recent '
                'traffic.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'severity': {
              'type': 'string',
              'enum': ['high', 'medium', 'low', 'info'],
              'description': 'Only return issues of this severity (optional)',
            },
            'category': {
              'type': 'string',
              'description': 'Only return issues in these categories, comma separated '
                  '(transport, headers, credentials, sqli, xss, disclosure, privacy, custom)',
            },
            'limit': {
              'type': 'integer',
              'minimum': 1,
              'maximum': 2000,
              'description': 'Maximum number of issues to return (default 100)',
            },
          },
        },
      },
      {
        'name': 'get_performance_metrics',
        'description':
            'Report runtime performance metrics: process memory usage (current and peak RSS) and '
                'aggregate capture statistics (request counts by method/status/domain, total size, '
                'average duration, error count). Call this when the user asks how much memory the app '
                'uses, whether capture is slowing things down, or wants a performance overview.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      // ---- 合并后的扩展工具 ----
      {
        'name': 'get_ssl_proxying_list',
        'description':
            'Show the SSL (HTTPS) capture scope: whitelist and blacklist domain rules and whether each is '
                'enabled. Call this when the user asks why some HTTPS traffic is not decrypted, or wants to see '
                'the current SSL capture rules.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'get_ja3_samples',
        'description':
            'List the JA3 fingerprints observed in Auto legacy-chain mode, with the measured result of our '
                'certificate on this device (ok = handshakes our CA/chain passed, reject = client refused it), the '
                'User-Agent, the SNI and which chain is currently pinned for that fingerprint. Use it to find old '
                'clients that reject interception, then call set_ja3_rule to pin a chain.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'only_rejected': {
              'type': 'boolean',
              'description': 'Only return fingerprints that refused our certificate at least once (default false).',
            },
          },
        },
      },
      {
        'name': 'set_ja3_rule',
        'description':
            'Pin a legacy CA chain for one JA3 fingerprint (or clear probing state). Auto mode then uses that chain '
                'directly for this client. Call get_ja3_samples first to get the hash. action=clear removes the rule, '
                'action=reset restarts chain probing for that fingerprint.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'ja3': {'type': 'string', 'description': 'JA3 MD5 hash from get_ja3_samples.'},
            'chain_id': {
              'type': 'string',
              'description': 'Legacy chain id: ov-g3c-emsign / dv-g3b-emsign / dv-g3c-emsign / ev-g3b-emsign / ev-g3c-emsign / ov-g3b-emsign / ov-g3c-aaa / dv-g3b-aaa. Required for action=pin.',
            },
            'action': {
              'type': 'string',
              'enum': ['pin', 'clear', 'reset'],
              'description': 'pin (default) pins the chain, clear removes the rule, reset restarts probing.',
            },
          },
          'required': ['ja3'],
        },
      },
      {
        'name': 'get_tool_catalog',
        'description':
            'Return this server\'s tool catalog grouped by capability (capture / rules / scripts / ssl / device / '
                'security / environment / runtime / meta ...). Call this first when the task is broad or you are '
                'unsure which tool to use, then call tools/list for the full JSON schema of the ones you need.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'get_client_setup',
        'description':
            'Return connection details for hooking an AI client up to this ProxyPin MCP server: endpoint, '
                'whether a Bearer token is required, and ready-to-paste commands for Claude Code / Codex / curl, '
                'plus the desktop stdio bridge command. Call this when the user asks how to connect an IDE or CLI.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'client': {
              'type': 'string',
              'description': 'Optional: claude | codex | cursor | curl | stdio (omit to get all)',
            },
          },
        },
      },
      {
        'name': 'keep_alive',
        'description':
            'Manage Android keep-alive for this app (or another package) so the MCP server and '
                'capture keep running in the background. Actions: status | enable | disable | apply | '
                'restore. It works through the adb-shell command set (deviceidle whitelist, appops '
                'RUN_*_IN_BACKGROUND, am set-inactive) executed over Shizuku, root or Dhizuku - no '
                'extra app install is needed, but one of those permission channels must be available. '
                'Call this when the user asks why capture stops in the background, wants the app to '
                'survive battery optimisation, or asks to turn keep-alive on or off.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': ['status', 'enable', 'disable', 'apply', 'restore'],
              'description': 'status=query only; enable/disable=persist the setting and apply; '
                  'apply=force apply now; restore=undo the changes (default status)',
            },
            'mode': {
              'type': 'string',
              'enum': ['auto', 'root', 'shizuku', 'dhizuku'],
              'description': 'Permission channel: auto picks the best available (default auto)',
            },
            'package': {
              'type': 'string',
              'description': 'Target package name; omit to use this app itself',
            },
          },
        },
      },
      {
        'name': 'get_mcp_audit',
        'description':
            'Read the MCP server audit log: recent tool calls with caller, duration, success flag, '
                'error message and argument names (argument values are never recorded, to avoid '
                'leaking captured traffic or credentials). Call this when the user asks what tools '
                'were called, why an AI client failed, or wants to review recent MCP activity.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'limit': {
              'type': 'integer',
              'minimum': 1,
              'maximum': 2000,
              'description': 'Maximum number of records to return (default 50, newest last)',
            },
            'tool': {
              'type': 'string',
              'description': 'Only return records for this tool name (optional)',
            },
            'only_failed': {
              'type': 'boolean',
              'description': 'Only return failed calls (optional)',
            },
          },
        },
      },
      {
        'name': 'calculator',
        'description':
            'One entry point for 27 calculation / conversion operations - the whole calculator. '
                'Pick `op`, then pass the matching arguments. Binary ops: int_convert (any-precision '
                'integer to hex/dec/bin/oct plus 8/16/32/64-bit signed-unsigned complement, '
                'big/little-endian hex and ASCII), bitwise (and/or/xor/not/shl/shr/sar/rol/ror), '
                'endian_swap, ieee754 (float32/64 bit layout), crc (crc32/crc16_ccitt/crc16_modbus/'
                'crc16_xmodem/crc16_ibm), hash (md5/sha1/sha256/sha384/sha512), mod_op (mod_pow/'
                'mod_inverse/gcd/lcm), codec (base64/base64url/hex/url), crypto (one action switch: '
                'hash/hmac/crc32/crc16/mod_pow/mod_inverse/gcd/lcm). Arithmetic: add, subtract, '
                'multiply, division, modulo, sum, floor, ceiling, round (exact for integers via big '
                'integers; round accepts mode: js-round/half-up/half-even/truncate). Statistics: '
                'mean, median, mode, min, max (mean/median accept precision; min/max stay exact for '
                'integers above 2^53). Trigonometry: sin, cos, tan, arcsin, arccos, arctan, '
                'degrees_to_radians, radians_to_degrees. '
                'Argument names from calculate-mcp are accepted too (firstNumber/secondNumber, '
                'minuend/subtrahend, numerator/denominator, numbers, number), and op names are '
                'normalised: degreesToRadians, ieee754_convert, data_codec, crypto_calc all work. '
                'Call this when analysing captured traffic and you need to decode an integer field, '
                'check a CRC, fix an endianness mistake, or do arithmetic the model should not guess at.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'op': {
              'type': 'string',
              'enum': [
                'int_convert', 'bitwise', 'endian_swap', 'ieee754', 'crc', 'hash', 'mod_op', 'codec',
                'crypto',
                'add', 'subtract', 'multiply', 'division', 'modulo', 'sum', 'floor', 'ceiling', 'round',
                'mean', 'median', 'mode', 'min', 'max',
                'sin', 'cos', 'tan', 'arcsin', 'arccos', 'arctan',
                'degrees_to_radians', 'radians_to_degrees',
                'degreesToRadians', 'radiansToDegrees', 'ieee754_convert', 'data_codec', 'crypto_calc',
              ],
              'description': 'Which operation to run',
            },
            'value': {'type': ['string', 'number'], 'description': 'Primary input (accepts "0x..", "0b..", decimal)'},
            'a': {'type': ['string', 'number'], 'description': 'Operand A'},
            'b': {'type': ['string', 'number'], 'description': 'Operand B / shift amount'},
            'values': {'type': 'array', 'description': 'Numeric array for sum / statistics ops'},
            'width': {'type': 'integer', 'description': 'Bit width for int_convert / bitwise (default 64 / 32)'},
            'widthBytes': {'type': 'integer', 'description': 'Byte width for endian_swap'},
            'operation': {'type': 'string', 'description': 'Bitwise operation name'},
            'shift': {'type': 'integer', 'description': 'Shift/rotate amount'},
            'precision': {'type': 'string', 'enum': ['float32', 'float64'], 'description': 'IEEE754 precision'},
            'algorithm': {'type': 'string', 'description': 'CRC or hash algorithm name'},
            'action': {'type': 'string', 'description': 'Sub-action for crc/hash/mod_op/codec'},
            'data': {'type': ['string', 'number'], 'description': 'Payload for crc / hash'},
            'input': {'type': ['string', 'number'], 'description': 'Payload for codec / ieee754'},
            'inputFormat': {'type': 'string', 'enum': ['hex', 'utf8', 'base64'], 'description': 'How to read data'},
            'base': {'type': ['string', 'number'], 'description': 'mod_pow base'},
            'exponent': {'type': ['string', 'number'], 'description': 'mod_pow exponent'},
            'modulus': {'type': ['string', 'number'], 'description': 'modulus'},
          },
          'required': ['op'],
        },
      },
      {
        'name': 'decode_grpc',
        'description':
            'Decode a gRPC over HTTP/2 message without its .proto file: split the length-prefixed '
                'frames, walk the protobuf wire format to recover field numbers, types and values '
                '(nested messages included), and read grpc-status / grpc-message from the trailers. '
                'Call this when you captured an application/grpc request or response and need to know '
                'which service method was called, what fields were on the wire, or why the call failed.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'body': {'type': 'string', 'description': 'Raw gRPC message body (hex or base64, see bodyFormat)'},
            'bodyFormat': {'type': 'string', 'enum': ['hex', 'base64'], 'description': 'How to read body (default hex)'},
            'contentType': {'type': 'string', 'description': 'Message content-type, e.g. application/grpc'},
            'path': {'type': 'string', 'description': 'HTTP/2 :path, e.g. /pkg.Service/Method'},
            'grpcStatus': {'type': ['string', 'number'], 'description': 'Trailer grpc-status, if captured'},
            'grpcMessage': {'type': 'string', 'description': 'Trailer grpc-message, if captured'},
          },
          'required': ['body'],
        },
      },
      {
        'name': 'batch',
        'description':
            'Run several MCP tool calls inside one request and chain their results, avoiding a '
                'round trip per step. `steps` is an ordered array of {"tool": name, "args": {...}}; a '
                'later step can pull a value out of an earlier result with a reference object of the '
                'form {"\$step": 0, "field": "result.hex"} (field supports dotted paths). Steps run in '
                'order; by default it stops at the first failure (set stop_on_error=false to continue). '
                'Nesting batch inside batch is rejected. Set mode=parallel (or pass parallel=true) to '
                'run independent read-only calls concurrently in one round-trip instead. Call this when '
                'a task needs several steps, such as decode a base64 field then swap endianness then '
                'compute its CRC.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'mode': {
              'type': 'string',
              'enum': ['chain', 'parallel'],
              'description':
                  'chain (default) runs `steps` in order and lets a later step reference an '
                  'earlier result; parallel runs `calls` concurrently in one round-trip '
                  '(read-only tools only).',
            },
            'steps': {
              'type': 'array',
              'description': 'mode=chain: ordered list of {"tool": "...", "args": {...}} (max 20)',
            },
            'calls': {
              'type': 'array',
              'maxItems': 50,
              'description': 'mode=parallel: list of {"tool": "...", "args": {...}}',
            },
            'parallel': {
              'type': 'boolean',
              'description': 'Alias of mode=parallel',
            },
            'stop_on_error': {
              'type': 'boolean',
              'description': 'Stop at the first failure (default: true for chain, false for parallel)',
            },
          },
        },
      },
      // ==================== Hosts / DNS override tools ====================
      {
        'name': 'list_hosts',
        'description':
            'List all Hosts rules (domain -> IP overrides, optional port) with their enabled '
                'state and hit counts. Call this before set_host, or when the user asks how '
                'domains are currently remapped.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'set_host',
        'description':
            'Create, update, enable/disable or remove a Hosts rule. Only the connection '
                'target is overridden - the HTTP Host header and TLS SNI keep the original '
                'domain, so certificates still validate. Useful for pointing a production '
                'domain at a test server or bypassing bad DNS.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': ['add', 'update', 'remove', 'toggle'],
              'description': 'Operation to perform (default add)',
            },
            'host': {
              'type': 'string',
              'description': 'Domain pattern, wildcards supported, e.g. *.example.com',
            },
            'to_address': {
              'type': 'string',
              'description': 'Target IP address (IPv4 or IPv6) for add/update',
            },
            'port': {
              'type': 'integer',
              'description': 'Optional port; omit or null to apply to every port',
            },
            'enabled': {
              'type': 'boolean',
              'description': 'For toggle: true to enable, false to disable',
            },
          },
          'required': ['action', 'host'],
        },
      },
      // ==================== Reverse proxy tools ====================
      {
        'name': 'list_reverse_proxy',
        'description':
            'List reverse-proxy routes (path prefix -> upstream) plus the enabled state, '
                'listen port and per-rule hit counts. Call this before set_reverse_proxy, '
                'or when the user asks how /api and friends are routed locally.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'set_reverse_proxy',
        'description':
            'Manage the reverse proxy: add/update/remove/toggle a route, switch the whole '
                'feature on or off, or change the listen port. Reversed traffic is forwarded '
                'through the normal capture chain, so it still shows up in the request list.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': ['add', 'update', 'remove', 'toggle', 'enable', 'set_port', 'list'],
              'description': 'Operation to perform',
            },
            'prefix': {
              'type': 'string',
              'description': 'Path prefix, must start with / (e.g. /api). Required for add/update/remove/toggle.',
            },
            'target': {
              'type': 'string',
              'description': 'Upstream base URL for add/update, e.g. http://127.0.0.1:3000',
            },
            'strip_prefix': {
              'type': 'boolean',
              'description': 'Drop the prefix before forwarding (default false)',
            },
            'host_header': {
              'type': 'string',
              'description': 'Optional Host header override sent upstream',
            },
            'enabled': {
              'type': 'boolean',
              'description': 'For toggle/enable: turn the rule or the whole feature on or off',
            },
            'port': {
              'type': 'integer',
              'description': 'For set_port: listen port (1-65535)',
            },
          },
          'required': ['action'],
        },
      },
      {
        'name': 'list_request_actions',
        'description':
            'List user-defined custom request actions (JS snippets shown in the request list '
                'context menu). Call this before run_request_action to get valid ids/names.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'run_request_action',
        'description':
            'Run a custom request action (configured by the user in the app) against one '
                'captured request. The script receives the request object and can use fetch() '
                'to push data to a webhook or transform it; returns console logs and output.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'action_id': {
              'type': 'string',
              'description': 'Custom action id or name (call list_request_actions first)',
            },
            'request_id': {
              'type': 'string',
              'description': 'Captured request id (from get_recent_requests / search_flows)',
            },
          },
          'required': ['action_id', 'request_id'],
        },
      },
      {
        'name': 'artex_health',
        'description':
            'ARTEX is a headless pentest toolbox running in Termux (:8787 API, :8788 capture '
                'proxy). Call this to check the service is alive and which version it reports. '
                'Its built-in LLM engine is always idle - YOU are the brain, ARTEX only stores '
                'tasks/findings and hosts the tool pool.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'artex_stats',
        'description': 'ARTEX global counters (tasks, assets, findings, engine mode, LLM state). '
            'Avoid hammering it while a task is running - the bridge blocks on slow queries.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'artex_list_tasks',
        'description': 'List ARTEX tasks so you can resume an old one instead of creating a duplicate.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'status': {
              'type': 'string',
              'description': 'Filter: created/running/paused/done (omit for all)',
            },
            'limit': {'type': 'integer', 'minimum': 1, 'maximum': 200},
          },
        },
      },
      {
        'name': 'artex_get_task',
        'description': 'Get one ARTEX task in full (intent, goals, scope, progress).',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'id': {'type': 'string', 'description': 'Task id'},
          },
          'required': ['id'],
        },
      },
      {
        'name': 'artex_create_task',
        'description':
            'Create an ARTEX task. IMPORTANT: put the IP/domain into `description` - ARTEX seeds '
                'the site/scope by parsing it, so a vague description creates no scope at all. '
                'Ask the user for the authorisation basis first.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'description': {
              'type': 'string',
              'description': 'What to test, with the target IP/domain written inside',
            },
            'goal': {
              'type': 'string',
              'description': 'One verifiable goal, e.g. "find a login entry"',
            },
            'name': {'type': 'string', 'description': 'Optional short name'},
          },
          'required': ['description'],
        },
      },
      {
        'name': 'artex_control_task',
        'description': 'Pause or resume an ARTEX task.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'id': {'type': 'string'},
            'action': {'type': 'string', 'enum': ['pause', 'resume']},
          },
          'required': ['id', 'action'],
        },
      },
      {
        'name': 'artex_add_goal',
        'description': 'Append (or revive) a goal on an ARTEX task - use it when a finding suggests '
            'a new direction.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'id': {'type': 'string'},
            'goal': {'type': 'string', 'description': 'One verifiable goal'},
          },
          'required': ['id', 'goal'],
        },
      },
      {
        'name': 'artex_list_findings',
        'description': 'List ARTEX findings (id/severity/title). Use artex_get_finding for detail.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'task_id': {'type': 'string', 'description': 'Omit for all tasks'},
            'limit': {'type': 'integer', 'minimum': 1, 'maximum': 500},
          },
        },
      },
      {
        'name': 'artex_get_finding',
        'description': 'Get one ARTEX finding with its raw evidence payload.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'id': {'type': 'string'},
          },
          'required': ['id'],
        },
      },
      {
        'name': 'artex_logs',
        'description': 'ARTEX engine log tail. Keep limit small (30-50): the ring buffer caps at '
            '3000 lines and polling too often slows the bridge down.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'limit': {'type': 'integer', 'minimum': 1, 'maximum': 300},
          },
        },
      },
      {
        'name': 'artex_list_tools',
        'description': 'List the ARTEX tool pool (built-in ~71 + the webpt ten). Run one with '
            'artex_run_tool.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'artex_run_tool',
        'description':
            'Run one ARTEX tool directly (bypasses the idle engine). params is passed through as '
                'the tool parameter object - e.g. {"target":"1.2.3.4","ports":"1-1000","banner":"1"} '
                'for webpt_port_scan. Synchronous and blocking: keep scans small (a full 1-65535 '
                'port scan blows the bridge timeout).',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'tool_key': {
              'type': 'string',
              'description': 'e.g. webpt_port_scan / webpt_subdomain_enum / webpt_dir_brute / '
                  'webpt_sqli_detect / webpt_xss_detect / webpt_ssrf_probe / webpt_jwt_attack / '
                  'webpt_hash_id / webpt_password_spray / webpt_webshell_gen',
            },
            'params': {
              'type': 'object',
              'description': 'Tool parameters, keys must match the tool definition',
            },
          },
          'required': ['tool_key'],
        },
      },
      {
        'name': 'artex_workspace_list',
        'description': 'List the artefact files a task wrote into its workspace.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'task_id': {'type': 'string'},
          },
          'required': ['task_id'],
        },
      },
      {
        'name': 'artex_workspace_read',
        'description': 'Read one workspace file (text). Use it to pull reports/evidence out.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'task_id': {'type': 'string'},
            'path': {'type': 'string', 'description': 'Path relative to the task workspace'},
          },
          'required': ['task_id', 'path'],
        },
      },
      {
        'name': 'rewrite',
        'description':
            'Read and edit the mock / rewrite rules (the same list as Settings > Request '
                'rewrite) - the rules-group entry point for "why was this response not '
                'rewritten?" and "turn this mock on". Actions: list (default, with indicators), '
                'match (which rule a URL hits, evaluated top-down - the first match wins), '
                'add / update / remove / toggle, enable_all / disable_all, scenarios (mock '
                'groups with counts) and scenario (batch enable / solo / clear one group). '
                'A rule is {url pattern, type, enabled, optional method, optional scenario} plus '
                'rewrite items; type=responseReplace + body mocks a whole response without '
                'touching the server. Everything is persisted to request_rewrite.json at once.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': [
                'list', 'match', 'add', 'update', 'remove', 'toggle',
                'scenarios', 'scenario', 'enable_all', 'disable_all',
              ],
              'description': 'Which operation to run (default list)',
            },
            'index': {
              'type': 'integer',
              'description': 'Rule index from list (update / remove / toggle)',
            },
            'indexes': {
              'type': 'array',
              'items': {'type': 'integer'},
              'description': 'remove: several rule indexes at once',
            },
            'url': {
              'type': 'string',
              'description':
                  'add / update: wildcard pattern such as *api.example.com/v1/user*; '
                      'match: the URL to test (full URL or host+path both work)',
            },
            'type': {
              'type': 'string',
              'enum': [
                'requestReplace', 'responseReplace', 'requestUpdate',
                'responseUpdate', 'redirect',
              ],
              'description': 'add: rule type (which phase the rule applies to)',
            },
            'name': {'type': 'string', 'description': 'Rule label (optional)'},
            'scenario': {
              'type': 'string',
              'description':
                  'add / update: mock group this rule belongs to; scenario action: the group '
                      'to operate on',
            },
            'method': {
              'type': 'string',
              'description': 'Only match this HTTP method (omit = any method)',
            },
            'enabled': {'type': 'boolean', 'description': 'Rule enabled flag'},
            'body': {
              'type': 'string',
              'description':
                  'add / update shortcut: replacement body text. Builds a '
                      'replaceResponseBody (or replaceRequestBody for request rules) item for you.',
            },
            'items': {
              'type': 'array',
              'description':
                  'Raw rewrite items. Each {type, enabled, values}; values keys depend on the '
                      'type - replaceResponseBody/replaceRequestBody use body (or bodyFile + '
                      'bodyType=file), header items use key/value, redirect uses redirectUrl, '
                      'query items use key/value, replaceResponseStatus uses statusCode.',
              'items': {
                'type': 'object',
                'properties': {
                  'type': {'type': 'string'},
                  'enabled': {'type': 'boolean'},
                  'values': {'type': 'object'},
                },
                'required': ['type'],
              },
            },
            'include_items': {
              'type': 'boolean',
              'description': 'list: also return each rule\'s items (extra file reads)',
            },
            'filter_scenario': {
              'type': 'string',
              'description': 'list: only rules of this scenario',
            },
            'solo': {
              'type': 'boolean',
              'description':
                  'scenario: enable only this group and disable every other rule',
            },
            'clear': {
              'type': 'boolean',
              'description': 'scenario: detach its rules from the group (rules are kept)',
            },
          },
        },
      },
  ];
}

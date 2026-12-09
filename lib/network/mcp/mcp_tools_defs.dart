part of 'mcp_server.dart';

/// `McpServer` 的工具定义表（从 mcp_server.dart 拆出，见 CHANGELOG v1.24.26）。
/// 纯静态数据，不依赖实例状态，故放在顶层函数里。
List<Map<String, dynamic>> _nativeToolsJson() {
  return [
      {
        'name': 'batch_call',
        'description':
            'Run several tools in ONE round-trip. Call this when you need results of '
            'multiple tools (for example list_flows then replay_request) and do not want '
            'to pay one network round-trip per call. Each entry is {"tool": name, '
            '"args": {...}}; results come back in the same order and one failing tool '
            'does not abort the rest (unless stop_on_error=true). Set parallel=true for '
            'read-only batches.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'calls': {
              'type': 'array',
              'maxItems': 50,
              'items': {
                'type': 'object',
                'properties': {
                  'tool': {'type': 'string', 'description': 'Tool name to invoke'},
                  'args': {
                    'type': 'object',
                    'description': 'Arguments passed to that tool',
                  },
                },
                'required': ['tool'],
              },
              'description': 'Up to 50 {tool, args} entries, executed in order',
            },
            'parallel': {
              'type': 'boolean',
              'default': false,
              'description':
                  'Run entries concurrently (results still returned in input order). '
                  'Only use for read-only batches: ordering is part of the semantics '
                  'for write tools.',
            },
            'width': {
              'type': 'integer',
              'minimum': 1,
              'maximum': 16,
              'description':
                  'Concurrency for parallel batches. Defaults to CPU count clamped to '
                  '2-8, where pure-IO queries stop getting faster.',
            },
            'stop_on_error': {
              'type': 'boolean',
              'default': false,
              'description':
                  'Stop at the first failing entry and report aborted/remaining. '
                  'Useful for write chains where later steps assume earlier success.',
            },
          },
          'required': ['calls'],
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
        'name': 'export_har',
        'description':
            'Export captured requests to HAR (HTTP Archive) format. Call this when the ' 
            'user wants to save traffic into a file, or hand it to another tool such as ' 
            'Chrome DevTools, Charles or Postman.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'limit': {
              'type': 'integer',
              'minimum': 1,
              'maximum': 2000,
              'description': 'Max requests to export (default 100)',
            },
            'request_ids': {
              'type': 'array',
              'items': {'type': 'string'},
              'description': 'Specific request IDs to export',
            },
          },
        },
      },
      {
        'name': 'import_har',
        'description':
            'Import HAR (HTTP Archive) data into the current ProxyPin session. Call this ' 
            'when the user has a .har file from another tool and wants to inspect or ' 
            'replay it inside ProxyPin.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'har_content': {
              'type': 'string',
              'description': 'HAR JSON content string',
            },
          },
          'required': ['har_content'],
        },
      },
      {
        'name': 'search_requests',
        'description':
            'Search and filter captured HTTP requests by URL, method, status code, header ' 
            'or body content. Call this when the user asks for a subset such as all 500 ' 
            'responses or every request containing a token, instead of listing ' 
            'everything.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'query': {'type': 'string', 'description': 'Keyword in URL'},
            'method': {
              'type': 'string',
              'description': 'HTTP Method (GET, POST...)',
            },
            'status_code': {
              'type': 'string',
              'description': 'Status code pattern (e.g. "200", "4xx", "5xx")',
            },
            'domain': {'type': 'string', 'description': 'Domain name filter'},
            'header_search': {
              'type': 'string',
              'description':
                  'Search in request/response headers (key or value)',
            },
            'request_body_search': {
              'type': 'string',
              'description': 'Search in request body',
            },
            'response_body_search': {
              'type': 'string',
              'description': 'Search in response body',
            },
            'min_duration': {
              'type': 'integer',
              'description': 'Minimum duration in ms',
            },
            'max_duration': {
              'type': 'integer',
              'description': 'Maximum duration in ms',
            },
            'limit': {
              'type': 'integer',
              'minimum': 1,
              'maximum': 2000,
              'description': 'Max results (default 20)',
            },
          },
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
        'name': 'get_curl',
        'description':
            'Generate a cURL command for a specific request. Call this when the user ' 
            'wants a quick copy-paste shell command; use generate_code when a real ' 
            'language binding is needed.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'request_id': {
              'type': 'string',
              'description': 'The ID of the request',
            },
          },
          'required': ['request_id'],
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
        'name': 'get_history_requests',
        'description':
            'List HTTP requests saved in a history session (see list_histories). Newest first, with host/method/status/keyword filters, paging and a compact mode. Call this after list_histories when the user wants to analyze the traffic of a previous capture session instead of the live buffer; then use get_request_details with the returned id.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'history_id': {
              'type': 'integer',
              'description': 'History session id from list_histories (required)',
            },
            'keyword': {
              'type': 'string',
              'description': 'Substring search across request/response bodies',
            },
            'side': {
              'type': 'string',
              'description': 'Search side for keyword: request, response or both (default both)',
              'enum': ['request', 'response', 'both'],
            },
            'host': {
              'type': 'string',
              'description': 'Filter by host keyword',
            },
            'method': {
              'type': 'string',
              'description': 'Filter by HTTP method (GET, POST...)',
            },
            'status_from': {
              'type': 'integer',
              'description': 'Minimum status code',
            },
            'status_to': {
              'type': 'integer',
              'description': 'Maximum status code',
            },
            'since_ms': {
              'type': 'integer',
              'description': 'Only requests at/after this epoch time in milliseconds',
            },
            'limit': {
              'type': 'integer',
              'minimum': 1,
              'maximum': 2000,
              'description': 'Max results (default 20)',
            },
            'offset': {
              'type': 'integer',
              'description': 'Offset for paging (default 0)',
            },
            'compact': {
              'type': 'boolean',
              'description': 'If true, return core fields only to cut tokens',
            },
          },
          'required': ['history_id'],
        },
      },
      {
        'name': 'diff_flows',
        'description':
            'Compare the request or response BODY of two captured flows and return a unified '
                'stat summary plus per-block samples (removed/added lines). Use it to answer "what '
                'changed between these two calls" without pulling both bodies and diffing yourself.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'id_a': {'type': 'string', 'description': 'Flow id (left side)'},
            'id_b': {'type': 'string', 'description': 'Flow id (right side)'},
            'side': {
              'type': 'string',
              'enum': ['request', 'response'],
              'description': 'Which side of the flow to compare, default response',
            },
            'history_id': {
              'type': 'integer',
              'description':
                  'Saved history session id (from list_histories). Omit to look in the live buffer.',
            },
            'ignore_whitespace': {
              'type': 'boolean',
              'description': 'Treat whitespace-only differences as identical (default false)',
            },
            'ignore_case': {'type': 'boolean', 'description': 'Case-insensitive compare'},
          },
          'required': ['id_a', 'id_b'],
        },
      },
      {
        'name': 'get_recent_requests',
        'description':
            'List recent HTTP requests, with domain and time filters, paging and a ' 
            'compact mode for token-efficient reads. Call this first when the user asks ' 
            'to see traffic, then follow up with get_request_details for a specific id.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'limit': {
              'type': 'integer',
              'minimum': 1,
              'maximum': 2000,
              'description': 'Max number of requests (default 20)',
            },
            'url_filter': {
              'type': 'string',
              'description': 'Filter by URL keyword',
            },
            'method': {
              'type': 'string',
              'description': 'Filter by HTTP Method (GET, POST...)',
            },
            'domain': {
              'type': 'string',
              'description': 'Filter by host / domain keyword',
            },
            'since_time': {
              'type': 'string',
              'description': 'Only requests at/after this time (YYYY-MM-DD or YYYY-MM-DD HH:mm)',
            },
            'end_time': {
              'type': 'string',
              'description': 'Only requests at/before this time (YYYY-MM-DD or YYYY-MM-DD HH:mm)',
            },
            'since_id': {
              'type': 'string',
              'description':
                  'Incremental poll: only return flows newer than this flow id. '
                  'Pass the id of the newest flow you already saw instead of re-reading it.',
            },
            'page': {
              'type': 'integer',
              'description': 'Page index (0-based) to page through older data (default 0)',
            },
            'compact': {
              'type': 'boolean',
              'description':
                  'If true, return core fields only (id/method/url/status/duration/contentType) to cut tokens',
            },
          },
        },
      },
      {
        'name': 'get_request_details',
        'description':
            '''Get full details (headers, body) of a specific request.

Response includes:
- request.body: Request body content
- request.bodySize: Body size in bytes
- request.bodyEncoding: Encoding type ('utf8', 'base64', or 'none')
- response.body: Response body content
- response.bodySize: Body size in bytes
- response.bodyEncoding: Encoding type ('utf8', 'base64', or 'none')

Body Encoding Rules:
- bodyEncoding='utf8': Text data (JSON, HTML, XML, etc.), use directly
- bodyEncoding='base64': Binary data (images, files, etc.), decode with base64.b64decode() in Python
- bodyEncoding='none': Empty body

Inline bodies are capped at 64KB (see bodyClipped / bodyHint). For larger bodies page
through them with body_offset/body_limit: each call returns a slice plus total/returned/
truncated, so keep increasing body_offset until truncated is false.

Call this when the user asks for the headers or body of one specific request; take the
request_id from get_recent_requests or search_requests.''',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'request_id': {
              'type': 'string',
              'description': 'The ID of the request',
            },
            'body_offset': {
              'type': 'integer',
              'minimum': 0,
              'description': 'Byte offset into the body (request and response). '
                  'Omit for the whole inline preview; use with body_limit to page a big body.',
            },
            'body_limit': {
              'type': 'integer',
              'minimum': 1,
              'maximum': 65536,
              'description': 'Max bytes per page when body_offset is used (default 16KB, max 64KB)',
            },
          },
          'required': ['request_id'],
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
        'inputSchema': {'type': 'object', 'properties': {}},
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
          },
          'required': ['request_id'],
        },
      },
      {
        'name': 'update_script',
        'description':
            'Create or update a JavaScript script that rewrites requests and responses. ' 
            'Call this when the user wants to inject, mock or sign traffic; check ' 
            'get_scripts or get_script_detail first if the script may already exist.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'name': {'type': 'string', 'description': 'Script name'},
            'url_pattern': {
              'type': 'string',
              'description': 'URL pattern to match (supports wildcard *)',
            },
            'script_content': {
              'type': 'string',
              'description': 'JavaScript code (onRequest/onResponse functions)',
            },
          },
          'required': ['name', 'url_pattern', 'script_content'],
        },
      },
      {
        'name': 'get_scripts',
        'description':
            'List all configured JavaScript rewrite scripts with their enabled state and match rules. Call this when '
                'the user asks which scripts exist, or before editing one with update_script.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'analyze_traffic',
        'description':
            'Aggregate the recent flows into a compact summary: totals, success/fail/pending, '
            'average duration, top hosts, status codes, content types, and the slowest / '
            'largest requests. Use this instead of pulling hundreds of flows and counting '
            'them yourself — one call, a few hundred tokens.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'limit': {
              'type': 'integer',
              'description': 'How many recent flows to analyze (default 500, max 2000)',
            },
            'top_n': {
              'type': 'integer',
              'description': 'Entries per bucket (default 8, max 30)',
            },
            'domain': {
              'type': 'string',
              'description': 'Only analyze flows whose host contains this keyword',
            },
          },
        },
      },
      {
        'name': 'diff_texts',
        'description':
            'Unified diff between two text blocks you already have in hand (two response '
            'bodies, two JSON payloads, two config snippets). Returns hunks with @@ headers, '
            '+/- lines and a one-line stats summary — no need to fetch flows or do the '
            'comparison yourself. Supports ignore_case / ignore_whitespace.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'left': {'type': 'string', 'description': 'The original text'},
            'right': {'type': 'string', 'description': 'The changed text'},
            'ignore_case': {'type': 'boolean'},
            'ignore_whitespace': {'type': 'boolean'},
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
        'name': 'flows',
        'description':
            'Find captured flows — the single entry point for listing, searching and '
            'reading saved sessions. Omit `history_id` for the live buffer; pass it to read '
            'a saved session (see list_histories). Pass `keyword` to full-text search '
            'request/response bodies (`side` = both|request|response), or `query` / '
            '`url_filter` to match the URL; combine with method / domain / host / status / '
            'duration filters. Returns newest first with {count, requests}.',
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
            'since_time': {'type': 'string', 'description': 'ISO time or epoch ms lower bound'},
            'end_time': {'type': 'string', 'description': 'ISO time or epoch ms upper bound'},
            'since_id': {'type': 'string', 'description': 'Incremental poll: only flows newer than this id'},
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
            'action: list (default) | approve {request_id, modifier?, method?, url?, '
            'headers?, body?} | reject {request_id, reason?} | toggle {enabled}.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': ['list', 'approve', 'reject', 'toggle'],
              'description': 'What to do (default: list)',
            },
            'request_id': {'type': 'string', 'description': 'Paused flow id (approve / reject)'},
            'modifier': {
              'type': 'string',
              'description': 'Optional rule describing the rewrite to apply on approve',
            },
            'method': {'type': 'string'},
            'url': {'type': 'string'},
            'headers': {'type': 'object'},
            'body': {'type': 'string'},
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
        'name': 'get_statistics',
        'description':
            'Get statistics of captured requests (methods, status codes, domains, sizes, ' 
            'durations). Call this when the user asks for an overview such as the error ' 
            'rate or the busiest domains.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'compare_requests',
        'description':
            'Compare two requests side by side. Call this when the user wants to know ' 
            'what differs between two calls, such as before and after a fix, or two login ' 
            'attempts.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'request_id_1': {
              'type': 'string',
              'description': 'First request ID',
            },
            'request_id_2': {
              'type': 'string',
              'description': 'Second request ID',
            },
          },
          'required': ['request_id_1', 'request_id_2'],
        },
      },
      {
        'name': 'find_similar_requests',
        'description':
            'Find requests similar to a given one (same URL pattern, method). Call this ' 
            'when the user wants to see every call to the same endpoint, for example to ' 
            'check whether a behaviour is consistent.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'request_id': {
              'type': 'string',
              'description': 'Reference request ID',
            },
            'limit': {
              'type': 'integer',
              'minimum': 1,
              'maximum': 2000,
              'description': 'Max results (default 10)',
            },
          },
          'required': ['request_id'],
        },
      },
      {
        'name': 'extract_api_endpoints',
        'description':
            'Extract and group unique API endpoints from captured traffic. Call this when ' 
            'the user wants the API surface of a host or an app rather than individual ' 
            'requests.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'domain_filter': {
              'type': 'string',
              'description': 'Filter by domain (optional)',
            },
          },
        },
      },
      // ==================== 安全分析工具（2.x 增强） ====================
      {
        'name': 'find_sensitive_data',
        'description':
            'Search captured requests for sensitive data: passwords, API keys, tokens, ' 
            'secrets, private keys, phone numbers and ID cards. Call this when the user ' 
            'asks whether secrets leak in traffic, or wants a request checked before ' 
            'sharing it.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'request_id': {
              'type': 'string',
              'description':
                  'Specific request ID (optional, defaults to recent 100)',
            },
            'search_body': {
              'type': 'boolean',
              'description': 'Search request bodies (default true)',
            },
          },
        },
      },
      {
        'name': 'get_cookie_info',
        'description':
            'Get cookie analysis for a domain or request (names, values, HttpOnly, ' 
            'Secure, domains). Call this when the user asks about session cookies or why ' 
            'a request appears unauthenticated.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'domain': {
              'type': 'string',
              'description': 'Domain to filter (e.g. example.com)',
            },
            'request_id': {
              'type': 'string',
              'description': 'Specific request ID (overrides domain)',
            },
          },
        },
      },
      {
        'name': 'get_domain_summary',
        'description':
            'Get a traffic summary for one domain (methods, status codes, average ' 
            'duration, error count). Call this when the user asks how a particular host ' 
            'is behaving.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'domain': {
              'type': 'string',
              'description': 'Domain to analyze (required)',
            },
          },
          'required': ['domain'],
        },
      },
      // ==================== Breakpoint Debugging Tools (1.3.1+) ====================
      {
        'name': 'toggle_breakpoint',
        'description':
            'Enable or disable breakpoint debugging globally. Call this when the user ' 
            'wants to pause traffic for manual inspection; pair it with ' 
            'get_pending_intercepts, approve_intercept and reject_intercept.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'enabled': {
              'type': 'boolean',
              'description': 'true to enable, false to disable',
            },
          },
          'required': ['enabled'],
        },
      },
      // ==================== Weak Network Simulation Tools (1.3.1+) ====================
      {
        'name': 'add_weak_network_rule',
        'description':
            'Add a weak-network simulation rule for a URL pattern (bandwidth limit, ' 
            'latency, jitter, packet loss or offline). Call this when the user wants to ' 
            'test how an app behaves on a poor connection.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'url_pattern': {
              'type': 'string',
              'description': 'URL pattern to match (supports wildcard *)',
            },
            'profile_id': {
              'type': 'string',
              'description':
                  'Preset profile ID. Built-in: weak, slow, g2, g3, g4, g5, wifi. Or use a custom profile ID.',
            },
            'enabled': {
              'type': 'boolean',
              'description': 'Enable this rule (default true)',
            },
          },
          'required': ['url_pattern', 'profile_id'],
        },
      },
      {
        'name': 'add_custom_network_profile',
        'description':
            'Create a custom weak-network profile with specific parameters (bandwidth, ' 
            'latency, jitter, loss rate). Call this before add_weak_network_rule when ' 
            'none of the built-in profiles match the conditions to simulate.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'name': {'type': 'string', 'description': 'Profile name'},
            'upload_kbps': {
              'type': 'integer',
              'description':
                  'Upload bandwidth limit in kbps (null = unlimited)',
            },
            'download_kbps': {
              'type': 'integer',
              'description':
                  'Download bandwidth limit in kbps (null = unlimited)',
            },
            'request_latency_ms': {
              'type': 'integer',
              'description': 'Request latency in milliseconds (default 0)',
            },
            'response_latency_ms': {
              'type': 'integer',
              'description': 'Response latency in milliseconds (default 0)',
            },
            'jitter_ms': {
              'type': 'integer',
              'description': 'Jitter in milliseconds (default 0)',
            },
            'loss_rate': {
              'type': 'number',
              'description': 'Packet loss rate 0.0-1.0 (default 0)',
            },
            'offline': {
              'type': 'boolean',
              'description': 'Simulate offline mode (default false)',
            },
          },
          'required': ['name'],
        },
      },
      {
        'name': 'list_weak_network_rules',
        'description':
            'List all weak-network simulation rules and profiles. Call this when the user ' 
            'asks which network conditions are configured, or to get a profile_id for ' 
            'add_weak_network_rule.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'remove_weak_network_rule',
        'description':
            'Remove a weak-network rule by URL pattern. Call this when the user wants to ' 
            'stop simulating poor conditions for a specific pattern.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'url_pattern': {
              'type': 'string',
              'description': 'URL pattern of the rule to remove',
            },
          },
          'required': ['url_pattern'],
        },
      },
      {
        'name': 'toggle_weak_network',
        'description':
            'Enable or disable weak-network simulation globally. Call this when the user ' 
            'wants to turn the feature on or off without deleting individual rules.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'enabled': {
              'type': 'boolean',
              'description': 'true to enable, false to disable',
            },
          },
          'required': ['enabled'],
        },
      },
      // ==================== Environment Variable Tools (1.3.1+) ====================
      {
        'name': 'list_environments',
        'description':
            'List all environments and their variables, and which one is active. Call ' 
            'this when the user asks what variables exist, or before switching ' 
            'environments.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'set_environment_variable',
        'description':
            'Set or update an environment variable, referenced in requests as ' 
            '{{variable_name}}. Call this when the user wants to change a value such as a ' 
            'host, token or version across many requests at once.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'key': {'type': 'string', 'description': 'Variable name'},
            'value': {
              'type': 'string',
              'description': 'Variable value (null to delete)',
            },
            'environment_id': {
              'type': 'string',
              'description':
                  'Target environment ID (default: global or active environment)',
            },
            'enabled': {
              'type': 'boolean',
              'description': 'Enable the variable (default true)',
            },
          },
          'required': ['key'],
        },
      },
      {
        'name': 'create_environment',
        'description':
            'Create a new named environment (e.g. Dev, Staging, Prod). Call this when the ' 
            'user needs a separate variable set for a different backend, then use ' 
            'set_active_environment to switch to it.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'name': {'type': 'string', 'description': 'Environment name'},
          },
          'required': ['name'],
        },
      },
      {
        'name': 'set_active_environment',
        'description':
            'Set the active environment by id, or pass null to deactivate it (only Global ' 
            'remains). Call this when the user wants requests to pick up a different ' 
            'variable set.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'environment_id': {
              'type': 'string',
              'description':
                  'Environment ID to activate, or empty string to deactivate',
            },
          },
        },
      },
      {
        'name': 'remove_environment',
        'description':
            'Remove a named environment by id; the Global environment cannot be removed. ' 
            'Call this when the user wants to delete a variable set that is no longer ' 
            'needed.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'environment_id': {
              'type': 'string',
              'description': 'Environment ID to remove',
            },
          },
          'required': ['environment_id'],
        },
      },
      {
        'name': 'toggle_environment_variables',
        'description':
            'Enable or disable the environment variable feature globally. Call this when ' 
            'the user wants {{...}} placeholders left untouched, for example while ' 
            'debugging substitution.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'enabled': {
              'type': 'boolean',
              'description': 'true to enable, false to disable',
            },
          },
          'required': ['enabled'],
        },
      },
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
        'name': 'get_current_activity',
        'description':
            'Get the current foreground activity and package name. Call this when the ' 
            'user asks which app is in front, or before driving a specific app with the ' 
            'tap and input tools.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'dump_ui',
        'description':
            'Dump the current Android UI hierarchy as a JSON array of elements (via the accessibility service, or via uiautomator over Shizuku / root when it is off). Call this ' 
            'when you need to locate a control by text or id before tapping it, which is ' 
            'more reliable than guessing coordinates.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'clickable_only': {
              'type': 'boolean',
              'description': 'Only include clickable elements (default false)',
            },
            'package_filter': {
              'type': 'string',
              'description': 'Filter by package name',
            },
          },
        },
      },
      {
        'name': 'tap_screen',
        'description':
            'Perform a tap at the given screen coordinates. Call this when the user wants ' 
            'to press somewhere on the device; prefer dump_ui to find the coordinates ' 
            'rather than guessing.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'x': {'type': 'integer', 'description': 'X coordinate'},
            'y': {'type': 'integer', 'description': 'Y coordinate'},
          },
          'required': ['x', 'y'],
        },
      },
      {
        'name': 'long_press',
        'description':
            'Perform a long press at the given coordinates for a duration. Call this when ' 
            'a plain tap is not enough, for example to open a context menu or trigger a ' 
            'copy action.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'x': {'type': 'integer', 'description': 'X coordinate'},
            'y': {'type': 'integer', 'description': 'Y coordinate'},
            'duration': {
              'type': 'integer',
              'description': 'Press duration in ms (default 50)',
            },
          },
          'required': ['x', 'y'],
        },
      },
      {
        'name': 'swipe_screen',
        'description':
            'Perform a swipe gesture from one point to another. Call this when the user ' 
            'wants to scroll a list, dismiss a card or reveal a drawer; adjust the ' 
            'duration for a fling instead of a slow drag.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'x1': {'type': 'integer', 'description': 'Start X'},
            'y1': {'type': 'integer', 'description': 'Start Y'},
            'x2': {'type': 'integer', 'description': 'End X'},
            'y2': {'type': 'integer', 'description': 'End Y'},
            'duration': {
              'type': 'integer',
              'description': 'Swipe duration in ms (default 300)',
            },
          },
          'required': ['x1', 'y1', 'x2', 'y2'],
        },
      },
      {
        'name': 'key_event',
        'description':
            'Send a hardware key event. Keycodes: 3=HOME, 4=BACK, 26=POWER, 82=MENU, ' 
            '187=RECENTS. Only 3/4/26/187 work via the accessibility service; other keycodes need root or Shizuku. Call this when the user wants to navigate back or home, or wake ' 
            'the screen.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'keycode': {
              'type': 'integer',
              'description':
                  'Android keycode (3=HOME, 4=BACK, 26=POWER, 82=MENU, 187=RECENTS)',
            },
          },
          'required': ['keycode'],
        },
      },
      {
        'name': 'input_text',
        'description':
            'Set text on the currently focused input element. Call this when the user ' 
            'wants to type into a field; tap it first so that it has focus.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'text': {'type': 'string', 'description': 'Text to input'},
          },
          'required': ['text'],
        },
      },
      {
        'name': 'screenshot',
        'description':
            'Take a screenshot and return it as Base64 PNG (requires root or Shizuku; the accessibility service cannot capture the screen). Call this ' 
            'when the user wants to see the current screen, or to visually confirm the ' 
            'result of a tap or input sequence.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'open_accessibility_settings',
        'description':
            'Open the Android accessibility settings page. Call this when the ' 
            'accessibility permission is missing and the device tools (tap, dump_ui, ' 
            'screenshot) are failing for that reason.',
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
      {
        'name': 'get_pending_intercepts',
        'description':
            'Get all requests and responses currently paused by breakpoint interception. ' 
            'Call this when the user wants to see what is waiting for a decision, then ' 
            'approve_intercept or reject_intercept each one.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'approve_intercept',
        'description':
            'Approve (release) a paused intercept, optionally modifying the request ' 
            'first. Call this to let a frozen request continue, with or without edits.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'request_id': {
              'type': 'string',
              'description': 'ID of the paused intercept',
            },
            'modifier': {
              'type': 'object',
              'description':
                  'Optional request modifications: method, url, headers, body',
              'properties': {
                'method': {'type': 'string'},
                'url': {'type': 'string'},
                'headers': {'type': 'object'},
                'body': {'type': 'string'},
              },
            },
          },
          'required': ['request_id'],
        },
      },
      {
        'name': 'reject_intercept',
        'description':
            'Reject a paused intercept; the request is aborted and the response is ' 
            'dropped. Call this when the user wants to block a specific call rather than ' 
            'edit it.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'request_id': {
              'type': 'string',
              'description': 'ID of the paused intercept',
            },
            'reason': {
              'type': 'string',
              'description': 'Rejection reason (optional)',
            },
          },
          'required': ['request_id'],
        },
      },
      // ==================== WebSocket Message Tools (v1.6.0+) ====================
      {
        'name': 'get_paused_websocket_messages',
        'description':
            'Get all WebSocket messages currently paused by interception. Call this when ' 
            'the user wants to inspect or decide on frozen WebSocket frames.',
        'inputSchema': {'type': 'object', 'properties': {}},
      },
      {
        'name': 'resume_websocket_message',
        'description':
            'Resume (release) a paused WebSocket message, optionally replacing the ' 
            'payload. Call this to let a frozen frame through, with or without edits.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'frame_id': {
              'type': 'string',
              'description': 'ID of the paused WebSocket frame',
            },
            'payload': {
              'type': 'string',
              'description': 'Optional modified payload (text messages only)',
            },
          },
          'required': ['frame_id'],
        },
      },
      {
        'name': 'abort_websocket_message',
        'description':
            'Abort a paused WebSocket message so it is dropped. Call this when the user ' 
            'wants to block a specific frame.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'frame_id': {
              'type': 'string',
              'description': 'ID of the paused WebSocket frame',
            },
            'reason': {
              'type': 'string',
              'description': 'Abort reason (optional)',
            },
          },
          'required': ['frame_id'],
        },
      },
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
                'Nesting batch inside batch is rejected. Call this when a task needs several dependent '
                'steps, such as decode a base64 field then swap endianness then compute its CRC.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'steps': {
              'type': 'array',
              'description': 'Ordered list of {"tool": "...", "args": {...}} objects (max 20)',
            },
            'stop_on_error': {
              'type': 'boolean',
              'description': 'Stop at the first failed step (default true)',
            },
          },
          'required': ['steps'],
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
  ];
}

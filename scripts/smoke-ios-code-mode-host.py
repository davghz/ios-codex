#!/usr/bin/env python3
"""Exercise the bundled Code Mode host, session storage and a nested tool callback."""
import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import threading


def smoke_legacy_host(binary):
    with tempfile.TemporaryFile() as errors:
        process = subprocess.Popen([binary, '--listen', 'stdio'], stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=errors)
        delegate_calls = []

        def send(message):
            payload = json.dumps(message, separators=(',', ':')).encode()
            process.stdin.write(struct.pack('<I', len(payload)) + payload)
            process.stdin.flush()

        def read_exact(length):
            data = process.stdout.read(length)
            if len(data) != length:
                errors.seek(0)
                raise RuntimeError('Host disconnected: ' + errors.read().decode(errors='replace'))
            return data

        def receive():
            length = struct.unpack('<I', read_exact(4))[0]
            if length > 64 * 1024 * 1024:
                raise RuntimeError('Host exceeded the protocol frame size limit')
            return json.loads(read_exact(length))

        def response(kind, request_id):
            while True:
                message = receive()
                if message['type'] == 'delegate/request':
                    request = message['request']
                    assert request['type'] == 'tool/invoke', request
                    invocation = request['invocation']
                    assert invocation['tool_name'] == {'name': 'echo', 'namespace': None}, invocation
                    assert invocation['input'] == {'value': 42}, invocation
                    delegate_calls.append(invocation)
                    send({'type': 'delegate/response', 'id': message['id'], 'result': {
                        'status': 'ok', 'value': {'type': 'tool/result', 'result': {'echo': 42}}}})
                elif (message['type'] == 'operation/response' and message.get('id') == request_id
                      and message['result']['status'] == 'error'):
                    raise AssertionError(message)
                elif message['type'] == kind and message.get('id') == request_id:
                    assert message['result']['status'] == 'ok', message
                    return message['result']['value']
                elif message['type'] not in ('cell/closed', 'operation/response'):
                    raise AssertionError(message)

        def request(request_id, method, **fields):
            send({'type': 'operation/request', 'id': request_id, 'request': {
                'method': method, 'sessionId': 'ios-smoke', **fields}})

        def execute(request_id, source, tools):
            request(request_id, 'session/execute', request={
                'tool_call_id': f'smoke-{request_id}', 'enabled_tools': tools,
                'source': source, 'yield_time_ms': 60000, 'max_output_tokens': 1000})
            result = response('execute/initialResponse', request_id)['Result']
            assert result['error_text'] is None, result
            assert result['content_items'] == [{'type': 'input_text', 'text': '42'}], result

        try:
            send({'type': 'connection/hello', 'supportedVersions': [1],
                  'requiredCapabilities': [], 'optionalCapabilities': []})
            hello = receive()
            assert hello['type'] == 'connection/ready' and hello['selectedVersion'] == 1, hello
            request(1, 'session/open')
            assert response('operation/response', 1)['type'] == 'session/ready'
            execute(2, 'store("answer", 6 * 7); text(load("answer"));', [])
            tools = [{'name': 'echo', 'tool_name': {'name': 'echo', 'namespace': None},
                      'description': 'Return the smoke-test input', 'kind': 'function',
                      'input_schema': {'type': 'object', 'properties': {'value': {'type': 'integer'}}},
                      'output_schema': None}]
            execute(3, 'const value = await tools.echo({value: load("answer")}); text(value.echo);', tools)
            assert len(delegate_calls) == 1
            request(4, 'session/shutdown')
            assert response('operation/response', 4)['type'] == 'session/closed'
            process.stdin.close()
            assert process.wait() == 0
            print('PASS: native host protocol, V8 JavaScript, session storage, async tool callback')
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait()


def smoke_grpc_host(binary):
    # Let the matching CLI speak its production gRPC protocol over the child's stdio.
    cli = binary.with_name('codex')
    if binary.name != 'codex-code-mode-host' or not cli.is_file():
        raise RuntimeError('The gRPC smoke test needs codex-code-mode-host beside its matching codex binary')

    cells = [
        'store("answer", 6 * 7); text("stored-" + load("answer"));',
        'const r = await tools.exec_command({cmd: "printf callback-" + load("answer")}); text(r.output.trim());',
    ]
    expected = ['stored-42', 'callback-42']

    def model_item(step, inputs):
        if step:
            call_id = f'cell-{step}'
            outputs = [item['output'] for item in inputs if item.get('type') == 'custom_tool_call_output'
                       and item.get('call_id') == call_id]
            if len(outputs) != 1:
                raise RuntimeError(f'Missing Code Mode result for {call_id}')
            output = outputs[0]
            texts = [output] if isinstance(output, str) else [item.get('text', '') for item in output]
            if not any(expected[step - 1] == line for text in texts for line in text.splitlines()):
                raise RuntimeError(f'Unexpected {call_id} output: {texts}')
        if step < len(cells):
            return {'type': 'custom_tool_call', 'name': 'exec', 'call_id': f'cell-{step + 1}',
                    'input': cells[step]}
        return {'type': 'message', 'id': 'done', 'role': 'assistant',
                'content': [{'type': 'output_text', 'text': 'smoke complete'}]}

    class Fixture(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            if self.path != '/v1/responses' or self.server.step > len(cells):
                self.send_error(404)
                return
            try:
                request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                step = self.server.step
                item = model_item(step, request['input'])
                response = {'id': f'resp-{step}'}
                events = [{'type': 'response.created', 'response': response},
                          {'type': 'response.output_item.done', 'item': item},
                          {'type': 'response.completed', 'response': response}]
                body = ''.join(f'data: {json.dumps(event)}\n\n' for event in events).encode()
                self.server.step += 1
                self.send_response(200)
                self.send_header('Content-Type', 'text/event-stream')
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (ValueError, KeyError, RuntimeError) as error:
                self.server.error = error
                self.send_error(400)

    with tempfile.TemporaryDirectory(prefix='code-mode-smoke-') as workspace, \
            ThreadingHTTPServer(('127.0.0.1', 0), Fixture) as server:
        server.step = 0
        server.error = None
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        home = Path(workspace, 'home')
        home.mkdir(mode=0o700)
        env = {**os.environ, 'CODEX_HOME': str(home)}
        command = [str(cli), '-c', 'model_provider="smoke"', '-c', 'model_providers.smoke.name="Loopback"',
                   '-c', f'model_providers.smoke.base_url="http://127.0.0.1:{server.server_port}/v1"',
                   '-c', 'model_providers.smoke.wire_api="responses"',
                   '-c', 'model_providers.smoke.request_max_retries=0',
                   '-c', 'model_providers.smoke.stream_max_retries=0',
                   '-c', 'features.code_mode_host={enabled=true,disable_in_process_fallback=true}',
                   '--enable', 'code_mode_only', 'exec', '--ephemeral', '--skip-git-repo-check',
                   '--sandbox', 'read-only', '-m', 'gpt-5.1-codex', 'Run the local Code Mode smoke test.']
        try:
            result = subprocess.run(command, cwd=workspace, env=env, stdin=subprocess.DEVNULL,
                                    capture_output=True, text=True, timeout=60)
        finally:
            server.shutdown()
            worker.join()
        if server.error:
            raise server.error
        if result.returncode or server.step != len(cells) + 1:
            raise RuntimeError(f'CLI exited {result.returncode} after {server.step} responses: {result.stderr}')
        print('PASS: production gRPC stdio client and host, V8 JavaScript, session storage, async tool callback')


def main():
    binary = Path(sys.argv[1] if len(sys.argv) > 1 else
                  '/var/jb/usr/libexec/codex-ios/codex-code-mode-host').absolute()
    help_text = subprocess.check_output([binary, '--help'], text=True, timeout=10)
    if '[default: grpc+stdio://]' in help_text:
        smoke_grpc_host(binary)
    else:
        smoke_legacy_host(binary)


if __name__ == '__main__':
    main()

#!/usr/bin/env python3
"""Exercise ownership, isolated prose, task returns, and resumable failures locally."""
import http.server
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading

requests = []
mode = 'separate'
fail_summary = False

class Model(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        global fail_summary
        payload = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        user = payload['messages'][-1]['content']
        system = payload['messages'][0]['content']
        grouping = '只决定归属，不撰写摘要' in system
        requests.append((grouping, user))
        if grouping:
            if mode == 'grouping_unavailable':
                self.send_response(503); self.end_headers(); return
            refs = re.findall(r'^#### 活动 (S\d+\.A\d+)$', user, re.M)
            groups = [dict(references=[ref], continuesPrevious=False, task=None) for ref in refs]
            if mode == 'link_prior':
                groups[0]['task'] = 'T1'
            if mode == 'return':
                groups[-1]['task'] = 'G1'
            if mode == 'continue' and '## 紧邻且可续接的 P1' in user:
                groups[0]['continuesPrevious'] = True
            if mode == 'continue_conflict':
                assert '## 紧邻且可续接的 P1' in user
                unrelated_task = re.search(r'^### (T\d+)\n核对合成解析$', user, re.M)
                assert unrelated_task
                groups[0].update(continuesPrevious=True, task=unrelated_task[1])
            if mode == 'invalid':
                groups = groups[:1]
            if mode == 'invalid_continuation':
                groups[-1]['continuesPrevious'] = True
            timeline_titles = {
                ref.split('.')[0]: ref for ref, group in zip(refs, groups)
                if not group['continuesPrevious']
            }
            content = json.dumps(dict(groups=groups, timelineTitles=timeline_titles), ensure_ascii=False)
            if mode in ('continue_conflict', 'invalid'):
                content = f'\n```json\n{content}\n```\n'
            if mode in ('unclosed_fence', 'unclosed_fence_with_fallback'):
                content = f'```json\n{content}'
        elif '分组已确定' in user:
            if fail_summary and 'SYNTHETIC_B' in user:
                self.send_response(503); self.end_headers(); return
            title = '核对合成解析。' if 'SYNTHETIC_A。' in user else '核对合成事项。'
            content = json.dumps(dict(title=title, summary='核对合成材料及其结果。'), ensure_ascii=False)
            if mode == 'continue_conflict':
                content = f'```\r\n{content}\r\n```'
        else:
            refs = re.findall(r'^### 来源 (S\d+)', user, re.M)
            content = '\n\n'.join(f'## [{ref}] 核对合成事项\n保留该时段的活动。' for ref in refs)
        body = json.dumps({'choices':[{'message':{'content':content},'finish_reason':'stop'}],
                           'usage':{'prompt_tokens':100,'completion_tokens':50,'total_tokens':150}}).encode()
        self.send_response(200); self.send_header('Content-Length',str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *_): pass

def main():
    global mode, fail_summary
    binary = str(Path(sys.argv[1]).resolve())
    server = http.server.ThreadingHTTPServer(('127.0.0.1',0),Model)
    threading.Thread(target=server.serve_forever,daemon=True).start()
    try:
        with tempfile.TemporaryDirectory(prefix='narrative-activities-') as directory:
            root = Path(directory); (root/'memories').mkdir()
            (root/'model.json').write_text(json.dumps(dict(baseURL=f'http://127.0.0.1:{server.server_port}', model='synthetic',requiresAPIKey=False)))
            env = dict(os.environ,COMPUTER_HISTORY_NOTIFICATIONS='0')
            def memory(minute, activities):
                file=root/'memories'/f'2020-01-01T00-{minute:02d}-00Z-ABCD-10min-memory-summary.md'
                file.write_text('---\ntitle: Synthetic\ndescription: Counts\n---\n### 本次活动\n'+activities)
                return file
            def generate(success=True, overwrite=False, error=None):
                result=subprocess.run([binary,'narrative','--out',str(root)]+(['--overwrite'] if overwrite else []),env=env,capture_output=True,text=True,timeout=30)
                assert (result.returncode==0)==success,result.stderr
                if error is not None:
                    assert error in result.stderr,result.stderr
                return json.loads((root/'narrative.json').read_text()) if (root/'narrative.json').exists() else None
            first=memory(0,'- **修改解析**：SYNTHETIC_A。\n- **交流**：SYNTHETIC_B。')
            original=first.read_bytes()
            fail_summary=True
            generate(success=False)
            assert not (root/'narrative.json').exists(), 'failed batch exposed partial replacement'
            assert len(requests)==3 and requests[0][0]
            assert 'SYNTHETIC_B' not in requests[1][1], 'task B contaminated task A prose'
            assert 'SYNTHETIC_A' not in requests[2][1], 'task A contaminated task B prose'
            before=len(requests); fail_summary=False
            grouped=generate()
            assert len(requests)==before+1, 'successful grouping/prose was charged again after retry'
            assert len(grouped['items'])==2
            selected = [i for i in grouped['items'] if i.get('isPreferredTimelineTitle')]
            assert len(selected) == 1 and selected[0]['sourceActivities'][first.name] == [2]
            assert len({i['taskID'] for i in grouped['items']})==2
            assert all(not i['title'].endswith('。') for i in grouped['items'])
            before=len(requests); generate()
            assert len(requests)==before, 'unchanged input caused inference'
            second=memory(10,'- **继续交流**：SYNTHETIC_B_NEXT。')
            mode='continue_conflict'; continued=generate()
            assert len(requests)==before+2, 'fenced JSON added a model request'
            recorded = [json.loads(p.read_text()) for p in (root/'requests').glob('*.json')]
            fenced = [r for r in recorded if (r.get('output') or '').startswith('\n```json\n')]
            assert len(fenced) == 1 and fenced[0]['status'] == 'success', 'recovered response lost its original output or success status'
            assert len(continued['items'])==2
            task=next(i for i in continued['items'] if second.name in i['sourceMemories'])
            assert task['summary']=='核对合成材料及其结果。'
            assert first.name in task['sourceMemories'] and task['sourceActivities'][first.name]==[2]
            previous=next(i for i in grouped['items'] if i['sourceActivities'][first.name]==[2])
            assert task['taskID']==previous['taskID'] and task['title']==previous['title'], 'unrelated task overrode continuation'
            assert task['isPreferredTimelineTitle'], 'continuation lost the selection for its original start'
            assert first.read_bytes()==original
            first.write_text(first.read_text()+'\n- **查看预约**：SYNTHETIC_C。')
            mode='separate'; regenerated=generate()
            assert len({(name,n) for i in regenerated['items'] for name,ns in i['sourceActivities'].items() for n in ns})==4
            (root/'summary.json').write_text(json.dumps(dict(timelineMode='fixed10min')))
            fixed=generate(overwrite=True)
            assert len(fixed['items'])==2 and all(len(i['sourceMemories'])==1 for i in fixed['items'])
            # Return within one batch retains three appearances and a shared task identity.
            (root/'summary.json').write_text(json.dumps(dict(timelineMode='continuous')))
            first.write_text('---\ntitle: Synthetic\ndescription: Counts\n---\n### 本次活动\n- **解析**：SYNTHETIC_A。\n- **交流**：SYNTHETIC_B。')
            second.write_text('---\ntitle: Synthetic\ndescription: Counts\n---\n### 本次活动\n- **解析验证**：SYNTHETIC_A_RETURN。')
            mode='return'; returned=generate(overwrite=True)
            assert len(returned['items'])==3
            ordered=sorted(returned['items'],key=lambda i:(i['timestamp'],min(min(ns) for ns in i['sourceActivities'].values())))
            assert ordered[0]['taskID']==ordered[2]['taskID']!=ordered[1]['taskID']
            assert len(ordered[0]['sourceMemories'])==len(ordered[2]['sourceMemories'])==1
            legacy = json.loads((root/'narrative.json').read_text())
            for item in legacy['items']: item.pop('taskID',None)
            (root/'narrative.json').write_text(json.dumps(legacy))
            third=memory(20,'- **恢复此前事项**：SYNTHETIC_RESUME。')
            mode='link_prior'; associated=generate()
            latest=next(item for item in associated['items'] if third.name in item['sourceMemories'])
            assert sum(item.get('taskID')==latest['taskID'] for item in associated['items'])>=2, 'legacy task was not promoted when linked'
            mode='separate'
            original_cache=(root/'narrative.json').read_bytes()
            originals={p.name:p.read_bytes() for p in (root/'memories').glob('*.md')}
            preview=root/'preview'
            result=subprocess.run([binary,'narrative','--out',str(root),'--day','2020-01-01','--overwrite','--preview-out',str(preview)],env=env,capture_output=True,text=True,timeout=30)
            assert result.returncode==0,result.stderr
            assert (preview/'narrative.json').exists() and (preview/'before-narrative.json').exists()
            assert not (preview/'model.json').exists() and not (preview/'requests').exists(), 'preview must reuse source credentials and budget ledger'
            assert (root/'narrative.json').read_bytes()==original_cache
            assert all((root/'memories'/name).read_bytes()==data for name,data in originals.items())
            with tempfile.TemporaryDirectory(prefix='narrative-failed-memory-') as failed_directory:
                root = Path(failed_directory); (root/'memories').mkdir()
                (root/'model.json').write_text(json.dumps(dict(baseURL=f'http://127.0.0.1:{server.server_port}', model='synthetic',requiresAPIKey=False)))
                failed = memory(0, '- **统计占位**：SYNTHETIC_FAILED_COUNTS。')
                failed.write_text(failed.read_text().replace('description: Counts', 'description: SYNTHETIC_FAILED_COUNTS\ngeneration: failed'))
                before = len(requests)
                generate(success=False)
                assert len(requests) == before, 'failed memory was sent to the timeline model'
                assert not (root/'narrative.json').exists(), 'failed memory became a formal timeline item'
                healthy = memory(10, '- **核对材料**：SYNTHETIC_HEALTHY。')
                partial = generate(success=False)
                assert len(partial['items']) == 1 and partial['items'][0]['sourceMemories'] == [healthy.name]
                assert all('SYNTHETIC_FAILED_COUNTS' not in user for _, user in requests[before:]), 'failed memory contaminated grouping or prose'
                partial['items'].append(dict(id='legacy-failed', timestamp='2020-01-01T00:00:00Z', title='Cached statistics', summary='SYNTHETIC_FAILED_COUNTS',
                    apps=[], sourceMemories=[failed.name], sourceRevisions={failed.name:hashlib.sha256(failed.read_bytes()).hexdigest()}))
                (root/'narrative.json').write_text(json.dumps(partial))
                saved = (root/'narrative.json').read_bytes()
                before = len(requests)
                generate(success=False)
                assert len(requests) == before and (root/'narrative.json').read_bytes() == saved
                failed.write_text(failed.read_text().replace('generation: failed', 'generation: model').replace('SYNTHETIC_FAILED_COUNTS', 'SYNTHETIC_RECOVERED'))
                recovered = generate()
                assert {name for item in recovered['items'] for name in item['sourceMemories']} == {failed.name, healthy.name}
                healthy.write_text(healthy.read_text().replace('description: Counts', 'description: Counts\ngeneration: failed'))
                third = memory(20, '- **继续核对材料**：SYNTHETIC_LATER。')
                mode = 'continue'; before = len(requests)
                interrupted = generate(success=False)
                latest = next(item for item in interrupted['items'] if third.name in item['sourceMemories'])
                assert latest['sourceMemories'] == [third.name], 'continuation bridged a failed source'
                assert all('SYNTHETIC_HEALTHY' not in user for _, user in requests[before:]), 'failed task was offered as history'
            for invalid_mode in ('invalid_continuation', 'invalid', 'unclosed_fence', 'unclosed_fence_with_fallback'):
                with tempfile.TemporaryDirectory(prefix='narrative-invalid-grouping-') as invalid_directory:
                    root = Path(invalid_directory); (root/'memories').mkdir()
                    config = dict(baseURL=f'http://127.0.0.1:{server.server_port}', model='synthetic', requiresAPIKey=False)
                    if invalid_mode == 'unclosed_fence_with_fallback':
                        config['fallback'] = dict(baseURL=config['baseURL'], model='synthetic-fallback', requiresAPIKey=False)
                    (root/'model.json').write_text(json.dumps(config))
                    mode = 'separate'
                    previous = memory(0, '- **准备资料**：SYNTHETIC_PREVIOUS。')
                    baseline = generate()['items'][0]
                    saved = (root/'narrative.json').read_bytes()
                    first = memory(10, '- **修改解析**：SYNTHETIC_A。\n- **交流**：SYNTHETIC_B。')
                    second = memory(20, '- **查看预约**：SYNTHETIC_C。')
                    if invalid_mode == 'invalid_continuation':
                        mode = 'grouping_unavailable'
                        before = len(requests)
                        generate(success=False, error='HTTP 503')
                        assert [grouping for grouping, _ in requests[before:]] == [True]
                        assert (root/'narrative.json').read_bytes() == saved
                    mode = invalid_mode
                    fail_summary = True
                    before = len(requests)
                    generate(success=False)
                    assert (root/'narrative.json').read_bytes() == saved, 'a partial batch replaced the existing timeline'
                    fail_summary = False
                    recovered = generate()
                    planning_calls = 2 if config.get('fallback') else 1
                    failed_prose_calls = 2 if config.get('fallback') else 1
                    assert [grouping for grouping, _ in requests[before:]] == (
                        [True] * planning_calls + [False] * (3 + failed_prose_calls)), (
                        'expected one grouping attempt, with only unfinished prose retried')
                    assert next(i for i in recovered['items'] if previous.name in i['sourceMemories']) == baseline
                    new_items = [i for i in recovered['items'] if previous.name not in i['sourceMemories']]
                    assert len(new_items) == 3 and all(len(i['sourceMemories']) == 1 for i in new_items)
                    assert sorted((name, n) for i in new_items for name, ns in i['sourceActivities'].items() for n in ns) == [
                        (first.name, 1), (first.name, 2), (second.name, 1)]
                    assert len({i['taskID'] for i in recovered['items']}) == 4
                    assert all(i['title'].startswith('核对合成') and i['summary'] == '核对合成材料及其结果。'
                               for i in new_items)
                    before = len(requests)
                    generate()
                    assert len(requests) == before, 'completed fallback produced new requests'
            with tempfile.TemporaryDirectory(prefix='narrative-full-input-') as full_directory:
                root=Path(full_directory);(root/'memories').mkdir()
                (root/'model.json').write_text(json.dumps(dict(baseURL=f'http://127.0.0.1:{server.server_port}', model='synthetic',requiresAPIKey=False,fullInput=True)))
                mode='separate'
                memory(0,'- **核对长材料**：'+('SYNTHETIC_LONG ' * 400)+'SOURCE_TAIL。')
                before=len(requests);generate()
                assert len(requests)==before+2
                assert all('SOURCE_TAIL' in user for _,user in requests[before:]), 'full source was clipped during grouping or prose generation'
            print('PASS: fenced JSON, invalid-grouping recovery, isolated prose, cached retry, continuation, revisions, failed-source isolation and full input')
    finally:
        server.shutdown(); server.server_close()

if __name__=='__main__': main()

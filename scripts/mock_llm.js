// 冒烟测试用的假模型服务：模仿 chat/completions 和 audio/transcriptions 两个接口。
// 用法：node scripts/mock_llm.js <端口>
const http = require('http');
const port = Number(process.argv[2] || 8790);

// 树洞聊天只回一句；要素由后台另一次请求整理（extract）
const treehole = { reply: '这也太气人了吧。他原话怎么说的？', asked_followup: true, crisis: false };
const extractFull = {
  episode: {
    what_happened: '被领导当众批评', what_i_said: null, feeling: '生气', inner_thought: null,
    people: [{ name: '王总', relation: '上司' }], setting: '周会', missing: ['what_i_said', 'inner_thought'],
  },
  behaviors: [{ state: '生气', action: '攥紧拳头', category: '手势', body_part: '手', trigger: null }],
  label: { mood: ['生气'], intensity: 4, addressee: '自言自语', context: '吐槽' },
  crisis: false,
};
const shot = {
  reply: '嘴上说没事，心里其实挺在意的吧。', app: '微信', counterpart: { name: '小李', relation: '朋友' },
  messages: [{ who: 'other', text: '周末还来吗' }, { who: 'me', text: '看情况吧' }], my_lines: ['看情况吧'],
  summary: '朋友约周末见面', emotions: ['犹豫'], topics: ['约饭'], phrases: ['看情况吧'], gap: '嘴上没拒绝，心里不想去',
  people: [], behaviors: [], facts: [{ category: '习惯作息', content: '他周末更想自己待着', about: null }],
};
const twin = { replies: ['行吧', '你说了算'], inner: '懒得争了' };
// 设了情境（很累）时分身回得不一样
// 对面是很亲、嘴损的朋友时，回得更随便
const twinClose = { replies: ['滚', '忙着呢'], inner: '又来烦我' };
const twinTired = { replies: ['不去了', '累'], inner: '只想回家躺着' };
const scenarios = { scenarios: [
  { scene: '周五晚上加班到十点，刚上地铁', mood: '烦', state: '很累' },
  { scene: '周六中午在家刚睡醒', mood: '平静', state: '刚睡醒' },
  { scene: '周三下午正在开会', mood: '焦虑', state: '正忙' },
] };
const question = { dimension: 'C', scene: '周五晚上十点你还在公司加班，王总在群里@你："方案明早能给我吗？"', mood: '烦', state: '很累', question: '你会怎么回？把要发出去的话原样打出来。' };
const extract = Object.assign({}, extractFull, { facts: [] });
const classify = {
  reply: '这个很你，记住了。',
  behaviors: [{ state: '紧张', action: '抖腿', category: '小动作', body_part: '腿', trigger: null }],
  dimensions: ['表达习惯'], emotions: ['无奈'], topics: ['朋友'], people: [{ name: '小李', relation: '朋友' }],
  phrases: ['行吧'], gap: '嘴上答应，心里不情愿', label: { mood: ['无奈'], intensity: 2, addressee: '朋友', context: '闲聊' },
};

http.createServer((req, res) => {
  const chunks = [];
  req.on('data', (c) => chunks.push(c));
  req.on('end', () => {
    res.setHeader('Content-Type', 'application/json');
    if (req.headers.authorization !== 'Bearer test-key') {
      res.statusCode = 401;
      return res.end('{"error":"bad key"}');
    }
    if (req.url.endsWith('/audio/transcriptions')) return res.end(JSON.stringify({ text: '今天被王总当众说了一顿' }));
    if (req.url.endsWith('/chat/completions')) {
      const body = JSON.parse(Buffer.concat(chunks).toString());
      const sys = body.messages[0].content;
      const last = body.messages[body.messages.length - 1].content;
      const hasImage = Array.isArray(last) && last.some((p) => p.type === 'image_url' && p.image_url.url.startsWith('data:image/'));
      if (sys.includes('聊天记录截图') && !hasImage) {
        res.statusCode = 400;
        return res.end('{"error":"no image"}');
      }
      let out = sys.includes('给他出一道题') ? question : sys.includes('设想 3 个') ? scenarios : sys.includes('聊天记录截图') ? shot : sys.includes('你要扮演一个真实的人') ? (sys.includes('【对面这个人】') && sys.includes('嘴损') ? twinClose : sys.includes('【他此刻的情境】') && sys.includes('很累') ? twinTired : twin) : sys.includes('树洞"，用户的') ? treehole : sys.includes('倾诉') ? extract : classify;
      // 测试用的暗号：检查上下文裁剪、残缺回复的修复
      const said = typeof last === 'string' ? last : '';
      if (said.startsWith('【条数】')) out = Object.assign({}, out, { reply: 'n=' + body.messages.length, asked_followup: false });
      let content = JSON.stringify(out);
      let finish = 'stop';
      if (said.startsWith('【截断】')) {
        content = JSON.stringify(out, null, 2);
        content = content.slice(0, Math.floor(content.length * 0.7));
        finish = 'length';
      }
      if (said.startsWith('【围栏】')) content = '好的，结果如下：\n```json\n' + content + '\n```';
      if (said.startsWith('【直说】')) content = '我在听，你慢慢说。';
      if (body.stream) {
        // 内核走流式
        res.setHeader('Content-Type', 'text/event-stream');
        const cut = Math.ceil(content.length / 3);
        for (let i = 0; i < content.length; i += cut) {
          res.write('data: ' + JSON.stringify({ choices: [{ delta: { content: content.slice(i, i + cut) }, finish_reason: null }] }) + '\n\n');
        }
        res.write('data: ' + JSON.stringify({ choices: [{ delta: {}, finish_reason: finish }] }) + '\n\n');
        return res.end('data: [DONE]\n\n');
      }
      return res.end(JSON.stringify({ choices: [{ message: { role: 'assistant', content }, finish_reason: finish }] }));
    }
    res.statusCode = 404;
    res.end('{}');
  });
}).listen(port, '127.0.0.1');

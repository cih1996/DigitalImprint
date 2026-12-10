// 冒烟测试用的假模型服务：模仿 chat/completions 和 audio/transcriptions 两个接口。
// 用法：node scripts/mock_llm.js <端口>
const http = require('http');
const port = Number(process.argv[2] || 8790);

const treehole = {
  reply: '这也太气人了吧。他原话怎么说的？',
  asked_followup: true,
  episode: {
    what_happened: '被领导当众批评', what_i_said: null, feeling: '生气', inner_thought: null,
    people: [{ name: '王总', relation: '上司' }], setting: '周会', missing: ['what_i_said', 'inner_thought'],
  },
  label: { mood: ['生气'], intensity: 4, addressee: '自言自语', context: '吐槽' },
  crisis: false,
};
const extract = { episode: Object.assign({}, treehole.episode, { feeling: '生气（补跑）' }), crisis: false };
const classify = {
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
      const out = sys.includes('树洞"，用户的') ? treehole : sys.includes('倾诉') ? extract : classify;
      return res.end(JSON.stringify({ choices: [{ message: { role: 'assistant', content: JSON.stringify(out) } }] }));
    }
    res.statusCode = 404;
    res.end('{}');
  });
}).listen(port, '127.0.0.1');

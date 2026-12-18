import { BookOpen, ChevronDown, Layers2, Monitor } from 'lucide-react';
import { ChatAvatar } from './ChatLauncher';

// Explicitly opt-in, separate from the user's draft, references and local messages.
export function ExampleThread() {
  return (
    <>
      <div className="chat-time">昨天 22:16</div>
      <div className="chat-mine">我怕一停下来，明早又找不回思路。</div>
      <div className="chat-answer">
        <ChatAvatar size={30} />
        <p>有没有哪天早上，你一坐下就知道该从哪儿写起？</p>
      </div>
      <div className="chat-time">今天 20:42</div>
      <div className="chat-mine">图三改完了，又有点写不动。我是在偷懒，还是该休息了？</div>
      <div className="chat-answer">
        <ChatAvatar size={30} />
        <div className="min-w-0 flex-1">
          <div className="chat-prose">
            <p>先歇会儿吧。今天用电脑比平时多了 44 分钟，光看时长很难判断你有多累。</p>
            <p>你昨天担心明早找不回思路。我翻到你上周三的日记，那次你收工前只留了一行提示，第二天就顺利接着写了。</p>
            <p>今晚也试试？给明早的自己留一句「从图三下面那段开始，先解释两组数据的差异。」</p>
          </div>
          <details
            className="chat-proof"
            onToggle={(e) => {
              if (e.currentTarget.open) e.currentTarget.scrollIntoView?.({ block: 'nearest' });
            }}
          >
            <summary><Layers2 size={15} />查看 2 条相关记录<ChevronDown size={15} /></summary>
            <div>
              <section>
                <h3><BookOpen size={16} />日记<time>12 月 9 日</time></h3>
                <p>“昨晚关电脑前写了一行，提醒自己先看图二的横轴。早上坐下来就接着写了，没再从头读一遍。”</p>
              </section>
              <section>
                <h3><Monitor size={16} />电脑活动<time>截至 20:42</time></h3>
                <div className="chat-bar">今日活跃<i />4 小时 32 分</div>
                <div className="chat-bar">前 14 天日均<i />3 小时 48 分</div>
              </section>
            </div>
          </details>
        </div>
      </div>
    </>
  );
}

type Explanation = [reason: string, advice: string];

const toolFailures: Record<string, Explanation> = {
  tool_not_found: ['工具未注册', '确认当前助手已开放该工具。'],
  parse_error: ['参数格式错误', '模型生成的参数不是有效的 JSON，请重新生成。'],
  parse_truncated: ['参数被截断', '缩短要写入的内容或调高模型输出上限。'],
  parse_not_object: ['参数结构错误', '工具参数必须是 JSON 对象，请重新生成。'],
  param_validation: ['参数校验失败', '检查必填参数是否齐全、参数类型是否正确。'],
  tool_execution: ['工具执行异常', '请查看该轮执行轨迹，核对工具和目标数据。'],
  record_conflict: ['记录已变化', '重新查询并核对最新内容后再修改。'],
  breaker_intercept: ['连续失败，暂停调用', '请先查看前几次调用的错误，修正后重新发送。'],
  permission_denied: ['权限拒绝', '请检查聊天设置中的记录权限。文件工具只允许访问 agent/ 内的文件。'],
  file_not_found: ['文件不存在', '先列出目录，确认文件名和相对路径。'],
  file_encoding: ['文件编码无效', '仅支持 UTF-8 文本。'],
  file_io: ['文件读写失败', '请检查文件权限、磁盘空间和文件占用情况。'],
  file_too_large: ['文件过大', '单个文件上限为 64 KiB，请拆分文件。'],
  edit_no_match: ['未找到要替换的原文', '重新读取文件，核对原文中的空格和换行。'],
  edit_ambiguous: ['原文匹配多处', '请提供更长的原文，明确要修改的位置。'],
};

const runFailures: Record<string, Explanation> = {
  message_format: ['消息无法序列化', '检查工具结果是否为空、调用标识是否匹配。'],
  invalid_tool_call: ['工具调用标识缺失或重复', '本批调用未执行。请检查模型的工具调用兼容性。'],
  empty_response: ['模型未返回文本或工具调用', '请重新生成，并检查模型输出上限。'],
  invalid_response: ['无法解析模型响应', '请检查接口协议及流式响应格式。'],
  response_size: ['模型返回的数据过长', '请缩小请求范围或分次处理。'],
  output_limit: ['已达到模型输出上限', '请在模型服务的高级设置中调高输出上限。'],
  incomplete: ['模型提前结束回复', '请缩短请求后重试。'],
  provider_error: ['模型服务返回错误', '请检查服务状态，稍后重试。'],
  disconnected: ['响应流意外中断', '请检查网络连接后重试。'],
  timeout: ['模型响应超时', '检查网络或调高模型服务的超时时间。'],
  connection: ['无法连接模型服务', '请检查网络和接口地址。'],
};

const httpFailures: Record<string, Explanation> = {
  '400': ['请求参数被拒绝', '检查模型名称、接口协议和工具调用支持情况。'],
  '401': ['模型服务认证失败', '请检查密钥是否正确或已失效。'],
  '402': ['模型服务要求付费', '请检查账户余额和可用额度。'],
  '403': ['模型服务拒绝访问', '请检查密钥是否有权调用此模型。'],
  '404': ['接口或模型不存在', '请检查服务地址、接口协议和模型名称。'],
  '413': ['请求体过大', '请减少引用或缩小文件读取范围。'],
  '422': ['模型请求校验失败', '请核对接口协议、参数和工具定义。'],
  '429': ['模型服务限流', '请稍后重试，或检查服务商的调用额度。'],
};

function lookup(source: Record<string, Explanation>, key: string): Explanation | undefined {
  return Object.hasOwn(source, key) ? source[key] : undefined;
}

export function describeToolFailure(code: string): Explanation {
  return lookup(toolFailures, code) ?? ['工具执行异常', '此记录未保存具体原因。'];
}

export function describeRunFailure(code: string): [stage: string, ...Explanation] {
  if (code === 'agent.session') {
    return ['会话存储', '无法读写会话文件', '请检查数据目录下的 session/chat 文件、权限和磁盘空间。'];
  }
  if (code === 'agent.step_limit') {
    return ['助手执行', '已达到本轮步数上限', '请拆分任务，减少单次对话中的连续调用。'];
  }
  if (code === 'agent.timeout' || code === 'timeout') {
    return ['助手执行', '本轮执行超时', '请缩小任务范围后重试。'];
  }
  if (code === 'agent.internal') {
    return ['助手执行', '未分类的内部错误', '请记录消息序号和执行时间，以便排查。'];
  }
  const [phase, reason] = code.split('.');
  if ((phase === 'request' || phase === 'followup') && reason) {
    const stage =
      reason === 'message_format'
        ? phase === 'followup'
          ? '组装工具结果'
          : '组装对话消息'
        : phase === 'followup'
          ? '工具调用后请求模型'
          : '首次请求模型';
    const status = /^http_([1-5]\d{2})$/.exec(reason)?.[1];
    if (status) {
      const [title, advice] =
        lookup(httpFailures, status) ??
        (status.startsWith('5')
          ? ['模型服务异常', '请检查服务状态，稍后重试。']
          : ['模型请求失败', '请检查模型地址、名称和参数。']);
      return [stage, `${title}（HTTP ${status}）`, advice];
    }
    const detail = lookup(runFailures, reason);
    if (detail) return [stage, ...detail];
  }
  return [
    code === 'provider' ? '模型服务' : '助手执行',
    '此记录未保存具体原因',
    '请结合请求次数和工具执行结果排查。新记录会提供更详细的故障信息。',
  ];
}

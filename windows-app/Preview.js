(() => {
  const fetchBoard = window.fetch.bind(window);
  const notes = new File(["I’s hole 原生界面预览\n"], "notes.txt", { type: "text/plain" });
  let messages = [
    { id: 1, sender: "Mac", content: "把这段交接笔记发到 Windows。", created_at: "2026-12-07 09:41:00" },
    { id: 2, sender: "Windows", content: "收到了，已复制到本地工作区。", created_at: "2026-12-07 09:42:00" },
    {
      id: 3, sender: "Mac", content: "附件也放在这里。", created_at: "2026-12-07 09:43:00",
      file_name: notes.name, file_size: notes.size, file_url: URL.createObjectURL(notes)
    },
  ];
  let nextId = 4;

  const json = (body, status = 200) => new Response(JSON.stringify(body), {
    status, headers: { "Content-Type": "application/json" }
  });

  function addMessage(sender, content, file) {
    const message = {
      id: nextId++, sender, content,
      created_at: new Date().toISOString().replace("T", " ").slice(0, 19),
    };
    if (file) {
      message.file_name = file.name;
      message.file_size = file.size;
      message.file_url = URL.createObjectURL(file);
      message.is_image = file.type.startsWith("image/");
    }
    messages.push(message);
    return json({ message }, 201);
  }

  function removeMessages(matches) {
    messages = messages.filter(message => {
      if (!matches(message)) return true;
      if (message.file_url) URL.revokeObjectURL(message.file_url);
      return false;
    });
  }

  window.fetch = async (input, options = {}) => {
    if (typeof input !== "string") return fetchBoard(input, options);
    const url = new URL(input, location.origin);
    if (url.origin !== location.origin || !url.pathname.startsWith("/api/")) {
      return fetchBoard(input, options);
    }
    const method = options.method || "GET";
    switch (`${method} ${url.pathname}`) {
      case "GET /api/whoami":
        return json({ auth_ok: true, device: "Windows", windows_url: "本机原生预览", mcp_url: "本机原生预览" });
      case "GET /api/messages": {
        const query = (url.searchParams.get("q") || "").toLowerCase();
        const since = Number(url.searchParams.get("since_id") || 0);
        return json({ messages: messages.filter(message => message.id > since &&
          [message.content, message.file_name || ""].some(text => text.toLowerCase().includes(query))) });
      }
      case "POST /api/messages": {
        const { sender, content } = JSON.parse(options.body);
        return addMessage(sender, content);
      }
      case "POST /api/upload": {
        const headers = new Headers(options.headers);
        const sender = decodeURIComponent(headers.get("X-Sender") || "Windows");
        const caption = decodeURIComponent(headers.get("X-Caption") || "");
        return addMessage(sender, caption, options.body);
      }
      case "POST /api/clear": {
        const { include_pinned } = JSON.parse(options.body);
        removeMessages(message => include_pinned || !message.pinned);
        return json({ ok: true });
      }
    }

    const match = url.pathname.match(/^\/api\/messages\/(\d+)(\/pin)?$/);
    if (match) {
      const message = messages.find(item => item.id === Number(match[1]));
      if (message && match[2] && method === "PATCH") {
        message.pinned = !message.pinned;
        return json({ message });
      }
      if (message && !match[2] && method === "DELETE") {
        removeMessages(item => item === message);
        return json({ ok: true });
      }
    }
    return json({ error: "Not found" }, 404);
  };
})();

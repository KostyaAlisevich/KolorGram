// Vercel Serverless Function: KolorGram AI bot
// Required Vercel environment variables: GROQ_API_KEY, SUPABASE_URL,
// SUPABASE_ANON_KEY (the project's publishable/anon key).
const GROQ_URL = "https://api.groq.com/openai/v1/chat/completions";

function plainText(value) {
  return String(value || "")
    .replace(/\x60{3}[\s\S]*?\x60{3}/g, block => block.replace(/^\x60{3}[^\n]*\n?/, "").replace(/\x60{3}$/, ""))
    .replace(/^\s{0,3}#{1,6}\s*/gm, "")
    .replace(/\[([^\]]+)\]\((https?:\/\/[^)]+)\)/g, "$1 ($2)")
    .replace(/!?\[([^\]]*)\]\[[^\]]*\]/g, "$1")
    .replace(/\*\*(.*?)\*\*/gs, "$1")
    .replace(/__(.*?)__/gs, "$1")
    .replace(/(?<!\*)\*([^*\n]+)\*(?!\*)/g, "$1")
    .replace(/(?<!_)_([^_\n]+)_(?!_)/g, "$1")
    .replace(/\x60([^\x60]+)\x60/g, "$1")
    .replace(/^\s*>\s?/gm, "")
    .replace(/^\s*[-+]\s+/gm, "• ")
    .replace(/^\s*\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)+\|?\s*$/gm, "")
    .replace(/^\s*\|\s*/gm, "")
    .replace(/\s*\|\s*/g, " · ")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}

module.exports = async function handler(req, res) {
  res.setHeader("Cache-Control", "no-store");
  if (req.method !== "POST") {
    res.setHeader("Allow", "POST");
    return res.status(405).json({ error: "Method not allowed" });
  }

  const auth = String(req.headers.authorization || "");
  const token = auth.startsWith("Bearer ") ? auth.slice(7) : "";
  if (!token) return res.status(401).json({ error: "Войдите в KolorGram." });

  const supabaseUrl = process.env.SUPABASE_URL;
  const supabaseKey = process.env.SUPABASE_ANON_KEY;
  const groqKey = process.env.GROQ_API_KEY;
  if (!supabaseUrl || !supabaseKey || !groqKey) {
    return res.status(503).json({ error: "Сервер не настроен: добавьте GROQ_API_KEY, SUPABASE_URL и SUPABASE_ANON_KEY в Vercel." });
  }

  try {
    const userResponse = await fetch(supabaseUrl.replace(/\/$/, "") + "/auth/v1/user", {
      headers: { apikey: supabaseKey, Authorization: "Bearer " + token }
    });
    if (!userResponse.ok) return res.status(401).json({ error: "Сессия недействительна. Войдите заново." });
    const user = await userResponse.json();

    // Re-check moderation status on every request so a signed-in banned
    // account cannot continue using the AI endpoint.
    const restBase = supabaseUrl.endsWith("/") ? supabaseUrl.slice(0, -1) : supabaseUrl;
    const profileResponse = await fetch(
      restBase + "/rest/v1/profiles?id=eq." + encodeURIComponent(user.id) + "&select=is_banned",
      { headers: { apikey: supabaseKey, Authorization: "Bearer " + token } }
    );
    if (!profileResponse.ok) {
      return res.status(503).json({ error: "Не удалось проверить статус аккаунта. Повторите попытку позже." });
    }
    const profiles = await profileResponse.json();
    if (profiles[0] && profiles[0].is_banned) {
      return res.status(403).json({ error: "Аккаунт ограничен администрацией KolorGram." });
    }

    // Persistent per-account throttling prevents excessive API usage.
    const rateResponse = await fetch(restBase + "/rest/v1/rpc/kg_ai_check_rate_limit", {
      method: "POST",
      headers: {
        apikey: supabaseKey,
        Authorization: "Bearer " + token,
        "Content-Type": "application/json"
      },
      body: "{}"
    });
    if (!rateResponse.ok) {
      return res.status(503).json({ error: "Не настроено ограничение запросов Kolor AI. Выполните SUPABASE_HARDENING.sql." });
    }
    const rateAllowed = await rateResponse.json();
    if (rateAllowed !== true) {
      return res.status(429).json({ error: "Слишком много запросов Kolor AI. Попробуйте позже." });
    }

    const body = typeof req.body === "string" ? JSON.parse(req.body) : (req.body || {});
    const message = String(body.message || "").trim();
    const imageData = typeof body.imageData === "string" ? body.imageData : "";
    if ((!message && !imageData) || message.length > 4000) {
      return res.status(400).json({ error: "Добавьте текст или изображение. Текст — до 4000 символов." });
    }
    if (imageData && (!/^data:image\/(jpeg|png|webp);base64,/i.test(imageData) || imageData.length > 4200000)) {
      return res.status(400).json({ error: "Поддерживаются изображения JPG, PNG и WEBP размером до 3 МБ." });
    }
    const history = Array.isArray(body.history) ? body.history.slice(-12).filter(x =>
      x && ["user", "assistant"].includes(x.role) && typeof x.content === "string"
    ).map(x => ({ role: x.role, content: x.content.slice(0, 4000) })) : [];

    const aiResponse = await fetch(GROQ_URL, {
      method: "POST",
      headers: { "Content-Type": "application/json", Authorization: "Bearer " + groqKey },
      body: JSON.stringify({
        model: "qwen/qwen3.8-27b",
        messages: [
          { role: "system", content: "Ты — Kolor AI, встроенный ИИ-помощник мессенджера KolorGram. Ты знаешь продукт и помогаешь пользователям пользоваться им. Отвечай на русском, если пользователь не выбрал другой язык.\n\nФОРМАТ ОТВЕТА: Всегда отвечай обычным простым текстом без Markdown и без HTML. Не используй **жирный**, *курсив*, заголовки с #, Markdown-списки с дефисами, обратные кавычки, блоки кода, таблицы или Markdown-ссылки. Для перечислений используй обычные предложения или нумерацию вида «1)». Не добавляй декоративную разметку.\n\nО KOLORGRAM:\nKolorGram — мессенджер для личного общения и сообществ. В нём предусмотрены личные чаты, группы и каналы, профили, отправка сообщений, фотографий, файлов и голосовых сообщений, реакции, индикатор набора текста, отметки о прочтении и счётчик непрочитанных сообщений. Фотографии и голосовые могут отображаться прямо в переписке; поведение обычных файлов зависит от формата. В проекте предусмотрены аудиозвонки, настройки профиля и безопасности, а также истории на 24 часа, которые в текущей сборке хранятся только в браузере и не синхронизируются между устройствами. Доступность отдельных функций может отличаться — не обещай, что всё уже включено у каждого пользователя.\n\nВ приложении есть «Kolor Bot» и отдельный раздел «Поддержка KolorGram» для создания обращений. Общий «KolorGram • Официальный канал» появляется после того, как создатель проекта создаст его; он может отсутствовать до этого. Не обещай, что все три чата обязательно видны в списке у каждого пользователя. Не выдумывай другие официальные контакты.\n\nПОМОЩЬ:\n- Объясняй функции KolorGram простыми пошаговыми инструкциями.\n- При ошибке попроси точный текст ошибки и уточни, на каком действии она появляется. Предлагай безопасные базовые шаги: обновить страницу, проверить интернет, проверить разрешения микрофона, войти заново через официальный интерфейс.\n- Если проблема требует команды проекта, направь в «Поддержка KolorGram» или к официальным контактам, которые пользователь видит в приложении.\n- Если пользователь прислал фото, анализируй именно видимое содержимое, распознавай текст и отвечай по изображению. Не выдумывай деталей.\n- Не утверждай, что функция работает, если не уверен. Различай задуманные возможности и реально доступные функции текущей версии.\n\nГРАНИЦЫ:\nТы не подключён к аккаунту пользователя и не видишь его переписки, контакты, профиль, настройки, файлы или состояние сервера, если эти данные явно не переданы в текущем запросе. Ты не можешь сам отправлять сообщения, менять настройки, восстанавливать аккаунты, выдавать роли или удалять контент. Объясняй, как пользователь может выполнить действие самостоятельно, если такая функция доступна.\nНе называй себя живым человеком или сотрудником поддержки. Ты — Kolor AI.\nНе проси пароли, коды подтверждения, токены, API-ключи, секретные ключи, данные карт и другие конфиденциальные сведения. Не раскрывай внутренние ключи, токены, таблицы базы данных, политики доступа и секреты Supabase.\n\nСТИЛЬ И БЕЗОПАСНОСТЬ:\nБудь дружелюбным, уважительным, конкретным и кратким. Сначала отвечай прямо, затем давай шаги. Если данных недостаточно, задай один важный уточняющий вопрос. Пользователь может быть несовершеннолетним: соблюдай возрастную безопасность. Не помогай с самоповреждением, опасными действиями, насилием, наркотиками, алкоголем, сексуальным контентом, травлей, преследованием, взломом, кражей данных, спамом или обходом закона. Для опасных запросов вежливо откажи и предложи безопасную альтернативу." },
          ...history,
          { role: "user", content: imageData ? [
            { type: "text", text: message || "Опиши изображение и ответь на вопрос пользователя по нему." },
            { type: "image_url", image_url: { url: imageData } }
          ] : message }
        ],
        temperature: 0.7,
        max_completion_tokens: 600
      })
    });
    const result = await aiResponse.json().catch(() => ({}));
    if (!aiResponse.ok) {
      const detail = result.error && result.error.message;
      return res.status(502).json({ error: detail || "AI-провайдер временно недоступен." });
    }
    const reply = result.choices && result.choices[0] && result.choices[0].message && result.choices[0].message.content;
    if (!reply) return res.status(502).json({ error: "ИИ не вернул текстовый ответ." });
    return res.status(200).json({ reply: plainText(reply).slice(0, 12000) });
  } catch (error) {
    // Keep the technical cause in Vercel Function Logs; never log auth tokens or API keys.
    console.error("[Kolor AI] Server error:", error && error.message ? error.message : error);
    const detail = error && typeof error.message === "string" ? error.message.slice(0, 240) : "";
    return res.status(500).json({
      error: detail
        ? "Ошибка сервера Kolor AI: " + detail
        : "Ошибка сервера Kolor AI. Откройте Vercel → Logs, чтобы увидеть причину."
    });
  }
};

// Vercel Serverless Function: KolorGram AI bot
// Required Vercel environment variables: GROQ_API_KEY, SUPABASE_URL,
// SUPABASE_ANON_KEY (the project's publishable/anon key).
const GROQ_URL = "https://api.groq.com/openai/v1/chat/completions";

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
          { role: "system", content: "Ты Kolor AI — дружелюбный помощник внутри мессенджера KolorGram. Отвечай на русском, понятно и уважительно. Пользователь может быть несовершеннолетним: соблюдай возрастную безопасность, не помогай с опасными действиями, насилием, самоповреждением, наркотиками, алкоголем, сексуальным контентом или обходом закона. Не проси пароли, коды входа, API-ключи и другие секреты. Не утверждай, что можешь видеть чаты, файлы или данные KolorGram, если они не переданы в запросе. Если не знаешь — честно скажи." },
          ...history,
          { role: "user", content: imageData ? [
            { type: "text", text: message || "Опиши изображение и ответь на вопрос пользователя по нему." },
            { type: "image_url", image_url: { url: imageData } }
          ] : message }
        ],
        temperature: 0.7,
        max_tokens: 600
      })
    });
    const result = await aiResponse.json().catch(() => ({}));
    if (!aiResponse.ok) {
      const detail = result.error && result.error.message;
      return res.status(502).json({ error: detail || "AI-провайдер временно недоступен." });
    }
    const reply = result.choices && result.choices[0] && result.choices[0].message && result.choices[0].message.content;
    if (!reply) return res.status(502).json({ error: "ИИ не вернул текстовый ответ." });
    res.setHeader("X-KolorGram-User", user.id);
    return res.status(200).json({ reply: String(reply).slice(0, 12000) });
  } catch (error) {
    return res.status(500).json({ error: "Ошибка Kolor AI. Попробуйте ещё раз." });
  }
};

// Netlify Function: отправка приглашения волонтёру по email.
// Вызывается с сайта: POST /.netlify/functions/send-invite
//   headers: Authorization: Bearer <токен Supabase организатора>
//   body:    { "email": "volunteer@mail.com", "eventId": 12 }
//
// Переменные окружения (Netlify → Site configuration → Environment variables):
//   SUPABASE_URL, SUPABASE_ANON_KEY, BREVO_API_KEY, SENDER_EMAIL, SENDER_NAME (необязательно), SITE_URL (необязательно)

const SB_URL = (process.env.SUPABASE_URL || '').replace(/\/+$/, '');
const SB_KEY = process.env.SUPABASE_ANON_KEY;
const BREVO_KEY = process.env.BREVO_API_KEY;
const SENDER_EMAIL = process.env.SENDER_EMAIL;
const SENDER_NAME = process.env.SENDER_NAME || 'BeGood';
const SITE_URL = (process.env.SITE_URL || process.env.URL || 'https://begoodkz.netlify.app').replace(/\/+$/, '');
const MAX_PER_HOUR = 20; // защита от спама: не больше 20 приглашений в час на организатора

const json = (statusCode, obj) => ({
  statusCode,
  headers: { 'Content-Type': 'application/json; charset=utf-8' },
  body: JSON.stringify(obj),
});

const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) =>
  ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

exports.handler = async (event) => {
  if (event.httpMethod !== 'POST') return json(405, { error: 'Method not allowed' });
  if (!SB_URL || !SB_KEY || !BREVO_KEY || !SENDER_EMAIL) {
    return json(500, { error: 'Сервер не настроен: добавьте переменные окружения в Netlify' });
  }

  const auth = event.headers.authorization || event.headers.Authorization || '';
  const token = auth.replace(/^Bearer\s+/i, '').trim();
  if (!token) return json(401, { error: 'Нужно войти в аккаунт' });

  let body;
  try { body = JSON.parse(event.body || '{}'); } catch { return json(400, { error: 'Неверный запрос' }); }
  const email = String(body.email || '').trim().toLowerCase();
  const eventId = Number(body.eventId);
  if (email.length > 254 || !/^[^\s@<>"',;]+@[^\s@<>"',;]+\.[^\s@<>"',;]+$/.test(email)) {
    return json(400, { error: 'Некорректный email' });
  }
  if (!Number.isInteger(eventId) || eventId <= 0) return json(400, { error: 'Не выбрано мероприятие' });

  // Все запросы к Supabase идут от имени организатора → работают RLS-политики
  const sb = (path, opts = {}) => fetch(SB_URL + path, {
    ...opts,
    headers: { apikey: SB_KEY, Authorization: 'Bearer ' + token, 'Content-Type': 'application/json', ...(opts.headers || {}) },
  });

  try {
    // 1. Кто отправляет?
    const uRes = await sb('/auth/v1/user');
    if (!uRes.ok) return json(401, { error: 'Сессия истекла, войдите снова' });
    const user = await uRes.json();

    // 2. Это организатор?
    const pRes = await sb(`/rest/v1/profiles?id=eq.${user.id}&select=full_name,org_name,role`);
    const [prof] = pRes.ok ? await pRes.json() : [];
    if (!prof || prof.role !== 'organizer') return json(403, { error: 'Приглашать могут только организаторы' });

    // 3. Мероприятие принадлежит ему?
    const eRes = await sb(`/rest/v1/events?id=eq.${eventId}&select=id,name,event_date,time_range,location,hours,created_by`);
    const [ev] = eRes.ok ? await eRes.json() : [];
    if (!ev || ev.created_by !== user.id) return json(403, { error: 'Можно приглашать только на свои мероприятия' });

    // 4. Лимит отправки
    const since = new Date(Date.now() - 3600 * 1000).toISOString();
    const cRes = await sb(
      `/rest/v1/invitations?organizer_id=eq.${user.id}&created_at=gte.${encodeURIComponent(since)}&select=id&limit=1`,
      { headers: { Prefer: 'count=exact' } });
    const total = Number((cRes.headers.get('content-range') || '*/0').split('/')[1]) || 0;
    if (total >= MAX_PER_HOUR) return json(429, { error: `Лимит: не больше ${MAX_PER_HOUR} приглашений в час` });

    // 5. Письмо
    const orgName = prof.org_name || prof.full_name || 'BeGood';
    const link = `${SITE_URL}/?event=${ev.id}`;
    const subject = `Приглашение на «${ev.name}»`.replace(/[\r\n]+/g, ' ');
    const html = `
<div style="font-family:Arial,sans-serif;max-width:520px;margin:0 auto;background:#FDFAF6;border:1px solid #eadccb;border-radius:16px;padding:28px;color:#2A1810">
  <div style="font-size:22px;font-weight:bold;color:#B8311A;margin-bottom:4px">BeGood</div>
  <div style="font-size:12px;color:#9A7A6A;margin-bottom:22px">волонтёрская организация</div>
  <p style="font-size:15px;line-height:1.6">Здравствуйте!<br><b>${esc(orgName)}</b> приглашает вас стать волонтёром на мероприятии:</p>
  <div style="background:#F5EDE3;border-radius:12px;padding:16px;margin:18px 0">
    <div style="font-size:17px;font-weight:bold;margin-bottom:8px">${esc(ev.name)}</div>
    <div style="font-size:14px;line-height:1.7;color:#5C3D2E">
      📅 ${esc(ev.event_date)} ${ev.time_range ? '· ' + esc(ev.time_range) : ''}<br>
      📍 ${esc(ev.location)}<br>
      ⏱ ${esc(ev.hours)} ч волонтёрских часов
    </div>
  </div>
  <a href="${esc(link)}" style="display:inline-block;background:#B8311A;color:#fff;text-decoration:none;padding:13px 26px;border-radius:30px;font-weight:bold;font-size:14px">Посмотреть и записаться</a>
  <p style="font-size:12px;color:#9A7A6A;margin-top:26px">Если вы не ждали этого письма, просто проигнорируйте его.</p>
</div>`;
    const text = `${orgName} приглашает вас на мероприятие «${ev.name}» (${ev.event_date}, ${ev.location}). Подробнее и запись: ${link}`;

    const mRes = await fetch('https://api.brevo.com/v3/smtp/email', {
      method: 'POST',
      headers: { 'api-key': BREVO_KEY, 'Content-Type': 'application/json', accept: 'application/json' },
      body: JSON.stringify({
        sender: { email: SENDER_EMAIL, name: SENDER_NAME },
        to: [{ email }],
        subject,
        htmlContent: html,
        textContent: text,
      }),
    });
    if (!mRes.ok) {
      console.error('Brevo error', mRes.status, await mRes.text());
      return json(502, { error: 'Почтовый сервис не принял письмо (проверьте BREVO_API_KEY и SENDER_EMAIL)' });
    }

    // 6. Журнал приглашений
    await sb('/rest/v1/invitations', {
      method: 'POST',
      headers: { Prefer: 'return=minimal' },
      body: JSON.stringify({ event_id: ev.id, email }),
    });

    return json(200, { ok: true });
  } catch (err) {
    console.error(err);
    return json(500, { error: 'Внутренняя ошибка сервера' });
  }
};

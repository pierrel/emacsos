/* Local transport policy for the pinned mmsd-tng 2.6.3 package. */
#ifndef EMACSOS_MMS_POLICY_H
#define EMACSOS_MMS_POLICY_H

#include <gio/gio.h>
#include <fcntl.h>
#include <unistd.h>

#define MMS_RESPONSE_LIMIT (1024 * 1024)
#define MMS_RESPONSE_SECONDS 60

static gboolean
mms_save_received (const char *path, const guint8 *pdu, gsize length,
                       const char *metadata, gsize metadata_length)
{
  g_autofree char *status = g_strconcat (path, ".status", NULL);
  GFileSetContentsFlags flags = G_FILE_SET_CONTENTS_CONSISTENT | G_FILE_SET_CONTENTS_DURABLE;
  return g_file_set_contents_full (path, (const char *) pdu, length, flags, 0600, NULL) &&
    g_file_set_contents_full (status, metadata, metadata_length, flags, 0600, NULL);
}

static gboolean
mms_claim_attempt (const char *marker)
{
  g_autofree char *parent = g_path_get_dirname (marker);
  int fd = open (marker, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
  int directory;
  gboolean durable;
  if (fd < 0)
    return FALSE;
  durable = fsync (fd) == 0;
  if (close (fd) != 0)
    durable = FALSE;
  directory = open (parent, O_RDONLY | O_DIRECTORY);
  if (directory < 0)
    return FALSE;
  if (fsync (directory) != 0)
    durable = FALSE;
  if (close (directory) != 0)
    durable = FALSE;
  return durable;
}

static gboolean
mms_http_uri (GUri *uri)
{
  return uri && g_uri_get_host (uri) && *g_uri_get_host (uri) &&
    !g_uri_get_userinfo (uri) && !g_uri_get_fragment (uri) &&
    (g_strcmp0 (g_uri_get_scheme (uri), "http") == 0 ||
     g_strcmp0 (g_uri_get_scheme (uri), "https") == 0);
}

static int
mms_uri_port (GUri *uri)
{
  int port = g_uri_get_port (uri);
  return port == -1 ? (g_str_equal (g_uri_get_scheme (uri), "https") ? 443 : 80) : port;
}

static gboolean
mms_allowed_location (const char *origin, const char *location)
{
  g_autoptr(GUri) expected = origin ? g_uri_parse (origin, G_URI_FLAGS_NONE, NULL) : NULL;
  g_autoptr(GUri) target = location ? g_uri_parse (location, G_URI_FLAGS_NONE, NULL) : NULL;
  return mms_http_uri (expected) && mms_http_uri (target) &&
    (!*g_uri_get_path (expected) || g_str_equal (g_uri_get_path (expected), "/")) &&
    !g_uri_get_query (expected) &&
    g_str_equal (g_uri_get_scheme (expected), g_uri_get_scheme (target)) &&
    g_ascii_strcasecmp (g_uri_get_host (expected), g_uri_get_host (target)) == 0 &&
    mms_uri_port (expected) == mms_uri_port (target);
}

static gboolean
mms_append_response (GByteArray *body, GBytes *chunk)
{
  gsize length;
  const guint8 *data = g_bytes_get_data (chunk, &length);
  if (length > MMS_RESPONSE_LIMIT - body->len)
    return FALSE;
  g_byte_array_append (body, data, length);
  return TRUE;
}

static void
mms_private_log (const gchar *domain, GLogLevelFlags level,
                 const gchar *message, gpointer user_data)
{
  /* Daemon/library diagnostics can include subjects, numbers and bearer URLs. */
  if (level & (G_LOG_LEVEL_ERROR | G_LOG_LEVEL_CRITICAL | G_LOG_LEVEL_WARNING))
    g_log_default_handler ("mmsdtng", level, "MMS service error; inspect local status.", NULL);
}

#endif

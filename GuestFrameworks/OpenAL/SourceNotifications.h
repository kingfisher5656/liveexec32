/*
 * AL_EXT_SOURCE_NOTIFICATIONS (alSourceAddNotification and
 * alSourceRemoveNotification), included by OpenAL.m only.
 *
 * Monster Hunter Freedom Unite treats a sound as playing until its
 * notification proc has seen AL_STOPPED, and starts the repeating part of its
 * music from the same proc. Without the extension New Game waits forever for
 * the menu's confirm sound.
 *
 * A guest thread watches the registered sources and calls the procs, so no
 * emulated code runs on CoreAudio's threads and this also works on the
 * simulator's silent renderer. Every call that changes what a watched source
 * reports goes through this file, so the thread sleeps while none is playing.
 * Looping is seen as the play position moving back, so a loop shorter than the
 * interval reports fewer turns than it makes.
 */
enum { LC32OpenALWatchIntervalNanoseconds = 10 * 1000 * 1000 };

typedef struct LC32OpenALNotification {
    struct LC32OpenALNotification *next;
    ALuint identifier;
    alSourceNotificationProc proc;
    ALvoid *userData;
    uint64_t serial;
} LC32OpenALNotification;

typedef struct LC32OpenALWatchedSource {
    struct LC32OpenALWatchedSource *next;
    LC32OpenALNotification *notifications;
    ALCcontext *context;
    ALuint sid;
    ALint state;        /* as last reported to the game */
    ALint processed;    /* likewise */
    ALint offset;       /* in samples, or -1 when it must not be compared */
    bool stateChanged;
    bool processedChanged;
    bool check;         /* look once, even if it was not playing */
} LC32OpenALWatchedSource;

typedef struct {
    ALuint sid;
    ALuint identifier;
    uint64_t serial;
} LC32OpenALEvent;

static pthread_mutex_t LC32OpenALWatchLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t LC32OpenALWatchCondition = PTHREAD_COND_INITIALIZER;
static LC32OpenALWatchedSource *LC32OpenALWatchedSources;
static uint64_t LC32OpenALNotificationSerial;
static bool LC32OpenALWatcherStarted;
/* Read without the lock: games that never use the extension skip all this. */
static atomic_bool LC32OpenALWatching;

static ALint LC32OpenALSourceInteger(ALuint sid, ALenum parameter) {
    ALint value = 0;
    alGetSourcei(sid, parameter, &value);
    return value;
}

static void LC32OpenALSourcesCall(LC32OpenALOpcode opcode, ALsizei count,
                                  const ALuint *sids) {
    LC32_OPENAL_PACKET();
    packet.words[0] = LC32_OPENAL_WORD(count);
    packet.words[1] = LC32_OPENAL_PTR(sids);
    LC32OpenALDispatch(opcode, &packet);
}

static void LC32OpenALSourceCall(LC32OpenALOpcode opcode, ALuint sid) {
    LC32_OPENAL_PACKET();
    packet.words[0] = LC32_OPENAL_WORD(sid);
    LC32OpenALDispatch(opcode, &packet);
}

static LC32OpenALWatchedSource *LC32OpenALFindWatchedSource(
        ALCcontext *context, ALuint sid) {
    LC32OpenALWatchedSource *source = LC32OpenALWatchedSources;
    while (source && (source->sid != sid || source->context != context))
        source = source->next;
    return source;
}

static void LC32OpenALForgetWatchedSource(LC32OpenALWatchedSource *source) {
    LC32OpenALWatchedSource **link = &LC32OpenALWatchedSources;
    while (*link != source) link = &(*link)->next;
    *link = source->next;
    while (source->notifications) {
        LC32OpenALNotification *next = source->notifications->next;
        free(source->notifications);
        source->notifications = next;
    }
    free(source);
}

static bool LC32OpenALHasNotification(const LC32OpenALWatchedSource *source,
                                      ALuint identifier) {
    for (const LC32OpenALNotification *entry = source->notifications; entry;
            entry = entry->next) {
        if (entry->identifier == identifier) return true;
    }
    return false;
}

/* Compare a source with what the game was last told. Lock held. */
static unsigned LC32OpenALCollectEvents(LC32OpenALWatchedSource *source,
                                        LC32OpenALEvent *events,
                                        unsigned count, unsigned capacity) {
    const ALint state = LC32OpenALSourceInteger(source->sid, AL_SOURCE_STATE);
    const ALint processed =
        LC32OpenALSourceInteger(source->sid, AL_BUFFERS_PROCESSED);
    ALint offset = -1;
    if (state == AL_PLAYING &&
            LC32OpenALHasNotification(source, AL_QUEUE_HAS_LOOPED) &&
            LC32OpenALSourceInteger(source->sid, AL_LOOPING)) {
        offset = LC32OpenALSourceInteger(source->sid, AL_SAMPLE_OFFSET);
    }
    const bool stateChanged = source->stateChanged || state != source->state;
    const bool processedChanged =
        source->processedChanged || processed > source->processed;
    const bool looped = offset >= 0 && offset < source->offset;

    unsigned wanted = 0;
    for (const LC32OpenALNotification *entry = source->notifications; entry;
            entry = entry->next) {
        const bool changed = entry->identifier == AL_SOURCE_STATE ?
            stateChanged : entry->identifier == AL_BUFFERS_PROCESSED ?
            processedChanged : looped;
        if (!changed) continue;
        if (count + wanted < capacity) {
            events[count + wanted] = (LC32OpenALEvent){
                source->sid, entry->identifier, entry->serial };
        }
        ++wanted;
    }
    if (count + wanted > capacity) {
        /* No room for all of them: leave the source for the next round,
         * unless it has more registrations than one round can ever hold. */
        if (count) return count;
        wanted = capacity;
    }
    source->state = state;
    source->processed = processed;
    source->offset = offset;
    source->stateChanged = false;
    source->processedChanged = false;
    source->check = false;
    return count + wanted;
}

static void LC32OpenALDeliverEvent(const LC32OpenALEvent *event) {
    alSourceNotificationProc proc = NULL;
    ALvoid *userData = NULL;
    /* An earlier proc may have removed this registration. */
    pthread_mutex_lock(&LC32OpenALWatchLock);
    for (LC32OpenALWatchedSource *source = LC32OpenALWatchedSources;
            source && !proc; source = source->next) {
        for (LC32OpenALNotification *entry = source->notifications; entry;
                entry = entry->next) {
            if (entry->serial != event->serial) continue;
            proc = entry->proc;
            userData = entry->userData;
            break;
        }
    }
    pthread_mutex_unlock(&LC32OpenALWatchLock);
    /* Unlocked: the procs query, refill and re-register their sources. */
    if (proc) proc(event->sid, event->identifier, userData);
}

/* Returns the native current context and whether the host temporarily
 * detached a context across AudioSession deactivation (words[1] != 0). */
static ALCcontext *LC32OpenALWatcherCurrentContext(bool *hostSuspended) {
    LC32_OPENAL_PACKET();
    LC32_OPENAL_CALL(alcGetCurrentContext);
    *hostSuspended = (packet.words[1] != 0);
    return (ALCcontext *)(uintptr_t)packet.words[0];
}

static void *LC32OpenALWatchSources(void *unused) {
    (void)unused;
    pthread_setname_np("LC32 OpenAL source notifications");
    LC32OpenALEvent events[64];
    for (;;) {
        unsigned count = 0;
        bool active = false;
        pthread_mutex_lock(&LC32OpenALWatchLock);
        bool hostSuspended = false;
        ALCcontext *context = LC32OpenALWatchedSources ?
            LC32OpenALWatcherCurrentContext(&hostSuspended) : NULL;
        for (LC32OpenALWatchedSource *source = LC32OpenALWatchedSources;
                source; source = source->next) {
            if (!context) {
                if (hostSuspended &&
                        (source->check || source->state == AL_PLAYING)) {
                    active = true;
                }
                continue;
            }
            if (source->context != context) continue;
            if (source->check || source->state == AL_PLAYING) {
                count = LC32OpenALCollectEvents(source, events, count,
                    sizeof(events) / sizeof(*events));
            }
            active |= source->check || source->state == AL_PLAYING;
        }
        if (!count) {
            if (active) {
                const struct timespec interval = {
                    0, LC32OpenALWatchIntervalNanoseconds };
                pthread_cond_timedwait_relative_np(&LC32OpenALWatchCondition,
                    &LC32OpenALWatchLock, &interval);
            } else {
                pthread_cond_wait(&LC32OpenALWatchCondition,
                    &LC32OpenALWatchLock);
            }
        }
        pthread_mutex_unlock(&LC32OpenALWatchLock);
        for (unsigned i = 0; i < count; ++i) LC32OpenALDeliverEvent(&events[i]);
    }
    return NULL;
}

static ALenum LC32OpenALSourceAddNotification(
        ALuint sid, ALuint identifier, alSourceNotificationProc proc,
        ALvoid *userData) {
    if (!proc) return AL_INVALID_VALUE;
    if (identifier != AL_SOURCE_STATE && identifier != AL_BUFFERS_PROCESSED &&
            identifier != AL_QUEUE_HAS_LOOPED) {
        return AL_INVALID_ENUM;
    }
    ALenum result = AL_NO_ERROR;
    /* First, so that from here on every delete waits for the lock. */
    LC32OpenALWatching = true;
    pthread_mutex_lock(&LC32OpenALWatchLock);
    ALCcontext *context = alcGetCurrentContext();
    if (!context || !alIsSource(sid)) {
        pthread_mutex_unlock(&LC32OpenALWatchLock);
        return AL_INVALID_NAME;
    }
    if (!LC32OpenALWatcherStarted) {
        pthread_t thread;
        if (pthread_create(&thread, NULL, LC32OpenALWatchSources, NULL) != 0) {
            pthread_mutex_unlock(&LC32OpenALWatchLock);
            return AL_OUT_OF_MEMORY;
        }
        pthread_detach(thread);
        LC32OpenALWatcherStarted = true;
    }

    LC32OpenALWatchedSource *source = LC32OpenALFindWatchedSource(context, sid);
    const bool isNew = !source;
    if (isNew && (source = calloc(1, sizeof(*source)))) {
        source->context = context;
        source->sid = sid;
        source->state = LC32OpenALSourceInteger(sid, AL_SOURCE_STATE);
        source->processed = LC32OpenALSourceInteger(sid, AL_BUFFERS_PROCESSED);
        source->offset = -1;
        source->next = LC32OpenALWatchedSources;
        LC32OpenALWatchedSources = source;
    }
    LC32OpenALNotification *entry = source ? source->notifications : NULL;
    while (entry && (entry->identifier != identifier || entry->proc != proc ||
            entry->userData != userData)) {
        entry = entry->next;
    }
    if (source && !entry && (entry = calloc(1, sizeof(*entry)))) {
        entry->identifier = identifier;
        entry->proc = proc;
        entry->userData = userData;
        entry->serial = ++LC32OpenALNotificationSerial;
        LC32OpenALNotification **tail = &source->notifications;
        while (*tail) tail = &(*tail)->next;
        *tail = entry;
        pthread_cond_signal(&LC32OpenALWatchCondition);
    }
    if (!entry) {
        if (source && isNew) LC32OpenALForgetWatchedSource(source);
        result = AL_OUT_OF_MEMORY;
    }
    pthread_mutex_unlock(&LC32OpenALWatchLock);
    return result;
}

/* Does not wait for a proc that is already running: the game may call this
 * from that proc, or while holding a lock the proc needs. */
static ALvoid LC32OpenALSourceRemoveNotification(
        ALuint sid, ALuint identifier, alSourceNotificationProc proc,
        ALvoid *userData) {
    if (!LC32OpenALWatching) return;
    pthread_mutex_lock(&LC32OpenALWatchLock);
    LC32OpenALWatchedSource *source =
        LC32OpenALFindWatchedSource(alcGetCurrentContext(), sid);
    if (source) {
        LC32OpenALNotification **link = &source->notifications;
        while (*link && ((*link)->identifier != identifier ||
                (*link)->proc != proc || (*link)->userData != userData)) {
            link = &(*link)->next;
        }
        if (*link) {
            LC32OpenALNotification *entry = *link;
            *link = entry->next;
            free(entry);
        }
        if (!source->notifications) LC32OpenALForgetWatchedSource(source);
    }
    pthread_mutex_unlock(&LC32OpenALWatchLock);
}

/* After play, stop, rewind or pause. A sound may start and end between two
 * looks, so starting one counts as a change by itself. Lock held. */
static void LC32OpenALNoteTransport(ALCcontext *context, ALuint sid,
                                    bool played) {
    LC32OpenALWatchedSource *source = LC32OpenALFindWatchedSource(context, sid);
    if (!source) return;
    /* A source that was started never reports AL_INITIAL: that one failed. */
    if (played &&
            LC32OpenALSourceInteger(sid, AL_SOURCE_STATE) != AL_INITIAL) {
        if (source->state != AL_PLAYING) source->stateChanged = true;
        /* Anything but a paused source starts its queue again. */
        if (source->state != AL_PAUSED) source->processed = 0;
        source->state = AL_PLAYING;
        source->offset = -1;
    }
    source->check = true;
    pthread_cond_signal(&LC32OpenALWatchCondition);
}

static void LC32OpenALTransport(LC32OpenALOpcode opcode, ALuint sid,
                                bool played) {
    if (!LC32OpenALWatching) {
        LC32OpenALSourceCall(opcode, sid);
        return;
    }
    pthread_mutex_lock(&LC32OpenALWatchLock);
    LC32OpenALSourceCall(opcode, sid);
    LC32OpenALNoteTransport(alcGetCurrentContext(), sid, played);
    pthread_mutex_unlock(&LC32OpenALWatchLock);
}

static void LC32OpenALTransportv(LC32OpenALOpcode opcode, ALsizei count,
                                 const ALuint *sids, bool played) {
    if (!LC32OpenALWatching || count <= 0 || !sids) {
        LC32OpenALSourcesCall(opcode, count, sids);
        return;
    }
    pthread_mutex_lock(&LC32OpenALWatchLock);
    LC32OpenALSourcesCall(opcode, count, sids);
    ALCcontext *context = alcGetCurrentContext();
    for (ALsizei i = 0; i < count; ++i)
        LC32OpenALNoteTransport(context, sids[i], played);
    pthread_mutex_unlock(&LC32OpenALWatchLock);
}

void alSourcePlay(ALuint sid) {
    LC32OpenALTransport(LC32_OPENAL_OP_alSourcePlay, sid, true);
}
void alSourceStop(ALuint sid) {
    LC32OpenALTransport(LC32_OPENAL_OP_alSourceStop, sid, false);
}
void alSourceRewind(ALuint sid) {
    LC32OpenALTransport(LC32_OPENAL_OP_alSourceRewind, sid, false);
}
void alSourcePause(ALuint sid) {
    LC32OpenALTransport(LC32_OPENAL_OP_alSourcePause, sid, false);
}
void alSourcePlayv(ALsizei ns, const ALuint *sids) {
    LC32OpenALTransportv(LC32_OPENAL_OP_alSourcePlayv, ns, sids, true);
}
void alSourceStopv(ALsizei ns, const ALuint *sids) {
    LC32OpenALTransportv(LC32_OPENAL_OP_alSourceStopv, ns, sids, false);
}
void alSourceRewindv(ALsizei ns, const ALuint *sids) {
    LC32OpenALTransportv(LC32_OPENAL_OP_alSourceRewindv, ns, sids, false);
}
void alSourcePausev(ALsizei ns, const ALuint *sids) {
    LC32OpenALTransportv(LC32_OPENAL_OP_alSourcePausev, ns, sids, false);
}

void alDeleteSources(ALsizei n, const ALuint *sources) {
    if (!LC32OpenALWatching || n <= 0 || !sources) {
        LC32OpenALSourcesCall(LC32_OPENAL_OP_alDeleteSources, n, sources);
        return;
    }
    /* Under the lock, so the watcher never asks for a deleted name: that
     * would leave an error for the game's next alGetError. */
    pthread_mutex_lock(&LC32OpenALWatchLock);
    LC32OpenALSourcesCall(LC32_OPENAL_OP_alDeleteSources, n, sources);
    ALCcontext *context = alcGetCurrentContext();
    for (ALsizei i = 0; i < n; ++i) {
        LC32OpenALWatchedSource *source =
            LC32OpenALFindWatchedSource(context, sources[i]);
        if (source && !alIsSource(sources[i]))
            LC32OpenALForgetWatchedSource(source);
    }
    pthread_mutex_unlock(&LC32OpenALWatchLock);
}

void alSourceUnqueueBuffers(ALuint sid, ALsizei numEntries, ALuint *bids) {
    LC32_OPENAL_PACKET();
    packet.words[0] = LC32_OPENAL_WORD(sid);
    packet.words[1] = LC32_OPENAL_WORD(numEntries);
    packet.words[2] = LC32_OPENAL_PTR(bids);
    if (!LC32OpenALWatching) {
        LC32_OPENAL_CALL(alSourceUnqueueBuffers);
        return;
    }
    pthread_mutex_lock(&LC32OpenALWatchLock);
    LC32OpenALWatchedSource *source =
        LC32OpenALFindWatchedSource(alcGetCurrentContext(), sid);
    const ALint before = source ?
        LC32OpenALSourceInteger(sid, AL_BUFFERS_QUEUED) : 0;
    LC32_OPENAL_CALL(alSourceUnqueueBuffers);
    if (source) {
        const ALint removed =
            before - LC32OpenALSourceInteger(sid, AL_BUFFERS_QUEUED);
        if (removed > 0) {
            /* The game was quicker than the watcher: still tell it. */
            if (removed > source->processed) source->processedChanged = true;
            source->processed = removed < source->processed ?
                source->processed - removed : 0;
            source->offset = -1;
            source->check = true;
            pthread_cond_signal(&LC32OpenALWatchCondition);
        }
    }
    pthread_mutex_unlock(&LC32OpenALWatchLock);
}

static void LC32OpenALForgetContext(ALCcontext *context) {
    for (LC32OpenALWatchedSource *source = LC32OpenALWatchedSources; source;) {
        LC32OpenALWatchedSource *next = source->next;
        if (source->context == context) LC32OpenALForgetWatchedSource(source);
        source = next;
    }
}

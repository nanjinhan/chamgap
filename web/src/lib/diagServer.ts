import { useEffect, useState } from 'react'
import { useNow } from '@/hooks/useNow'
import { parseTs } from './nodeState'
import { supabase } from './supabase'

/**
 * Checks for a diagnostic service heartbeat in the last two minutes.
 */
export function useDiagServer(): { alive: boolean | null; lastAt: string | null } {
  const now = useNow()
  const [lastAt, setLastAt] = useState<string | null | undefined>(undefined)
  useEffect(() => {
    if (!supabase) return
    const db = supabase
    let alive = true
    const load = async () => {
      const { data } = await db
        .from('service_status')
        .select('updated_at')
        .order('updated_at', { ascending: false })
        .limit(1)
      if (alive) setLastAt((data as { updated_at: string }[] | null)?.[0]?.updated_at ?? null)
    }
    void load()
    const id = setInterval(() => void load(), 30_000)
    return () => {
      alive = false
      clearInterval(id)
    }
  }, [])
  if (lastAt === undefined) return { alive: null, lastAt: null }
  return { alive: lastAt != null && now - parseTs(lastAt) < 120_000, lastAt }
}

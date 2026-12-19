// SPDX-License-Identifier: GPL-2.0-or-later
using System;

namespace Kedge.Engine;

/// <summary>Status codes; must match kedge_status in include/kedge_engine.h.</summary>
public enum EngineStatus
{
    Ok = 0,
    Argument = 1,
    Key = 2,
    Format = 3,
    NotFound = 4,
    Command = 5,
    DifferentDatabase = 6,
    ReadOnly = 7,
    Internal = 99,
}

public sealed class EngineException : Exception
{
    public EngineStatus Status { get; }

    public EngineException(EngineStatus status, string message, Exception? inner = null)
        : base(message, inner)
    {
        Status = status;
    }
}

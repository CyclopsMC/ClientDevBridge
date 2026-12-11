package org.cyclops.clientdevbridge.mcadapter;

import net.minecraft.client.gui.components.events.GuiEventListener;
import net.minecraft.client.gui.components.inventory.SlotGroup;
import net.minecraft.client.gui.components.inventory.SlotWidget;
import net.minecraft.client.gui.screens.inventory.AbstractContainerScreen;
import net.minecraft.world.inventory.Slot;

import javax.annotation.Nullable;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;

/**
 * Finding the widget a slot is drawn by, which is how Minecraft 26.4 talks about slots on screen.
 *
 * 26.4 gave every slot a {@link SlotWidget}, grouped into {@link SlotGroup}s by section, and moved
 * the screen's own slot handling onto them: {@code slotClicked} takes the widget rather than the
 * slot, and the hovered slot is a method returning a widget rather than a field holding a slot.
 * The {@link Slot} is still what the menu and the protocol talk about, so this is the bridge between
 * the two.
 *
 * @author rubensworks
 */
public final class SlotWidgets {

    /**
     * {@code AbstractContainerScreen.getHoveredSlot}, or null if it is not where it was expected.
     *
     * By reflection because it is {@code protected} and cannot be widened: the creative and the
     * recipe-book screens override it, and an access transformer that widens a method leaves every
     * override narrowing it, so recompiling Minecraft fails. Those overrides are also exactly why it
     * is called rather than reimplemented -- the creative screen decides what is under the pointer
     * differently, and a snapshot should say what the screen thinks, not what a copy of the base
     * class would.
     */
    @Nullable
    private static final Method GET_HOVERED_SLOT = findGetHoveredSlot();

    @Nullable
    private static Method findGetHoveredSlot() {
        try {
            Method method = AbstractContainerScreen.class.getDeclaredMethod("getHoveredSlot");
            method.setAccessible(true);
            return method;
        } catch (NoSuchMethodException | RuntimeException e) {
            return null;
        }
    }

    /**
     * The widget that draws this slot, or null when the screen has none for it.
     *
     * Through the screen's public children rather than its private list of groups: the groups are
     * added as widgets, so they are already there.
     */
    @Nullable
    public static SlotWidget widgetFor(AbstractContainerScreen<?> screen, Slot slot) {
        for (GuiEventListener child : screen.children()) {
            if (child instanceof SlotGroup group) {
                for (SlotWidget widget : group.children()) {
                    if (widget.slot() == slot) {
                        return widget;
                    }
                }
            }
        }
        return null;
    }

    /** The slot under the pointer, as the screen itself decides it, or null for none. */
    @Nullable
    public static Slot hoveredSlot(AbstractContainerScreen<?> screen) {
        if (GET_HOVERED_SLOT == null) {
            return null;
        }
        try {
            Object widget = GET_HOVERED_SLOT.invoke(screen);
            return widget instanceof SlotWidget slotWidget ? slotWidget.slot() : null;
        } catch (IllegalAccessException | InvocationTargetException e) {
            // A hover highlight is a detail of the snapshot, not worth failing it over.
            return null;
        }
    }

    private SlotWidgets() {
    }

}
